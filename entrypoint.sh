#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 expliyh
#
# macvlan-host-shim: 让 NAS 宿主机与 macvlan 容器双向互通
#
# 原理：
#   macvlan 子接口和自己的父接口在 L2 上互相隔离，所以
#     宿主 -> 容器、容器 -> 宿主 两个方向默认都不通。
#   解决办法：
#     1. 在父接口上再建一个 macvlan "shim" 接口；
#     2. 把宿主的主 IP 也复制到 shim 上，这样容器 ARP 宿主时
#        会拿到 shim 的 MAC，流量由兄弟接口承接；
#     3. 给每个容器加 /32 路由指向 shim；
#        如果系统有策略路由（如绿联 NAS 的 table_bridge0），
#        这些 /32 也必须同步写进对应策略表，否则回包会被拉回父接口。
#
# 运行要求：host network namespace + CAP_NET_ADMIN + docker.sock
set -u

PARENT="${PARENT:-}"                 # macvlan 的父接口，如 eth0 / br0 / bridge0（必填）
NETWORK="${NETWORK:-macvlan}"        # 需要纳管的 docker macvlan 网络名
SHIM="${SHIM:-mac-host-shim}"        # 宿主机侧 shim 接口名
HOST_CIDR="${HOST_CIDR:-}"           # 要复制到 shim 上的宿主地址，如 192.168.1.10/24；留空则自动探测
SHIM_IP="${SHIM_IP:-}"               # 可选：给 shim 额外加一个独立地址（如 192.168.1.250/32）
SUBNET="${SUBNET:-}"                 # 可选：网络不存在时用来创建
GATEWAY="${GATEWAY:-}"
RESYNC_INTERVAL="${RESYNC_INTERVAL:-30}"
SOCK="${SOCK:-/var/run/docker.sock}"
API="http://localhost"

log() { echo "$(date '+%F %T') $*"; }
api() { curl -s --unix-socket "$SOCK" "$@"; }

detect_host_cidr() {
  [ -n "$HOST_CIDR" ] && return 0
  HOST_CIDR=$(ip -4 -o addr show dev "$PARENT" scope global 2>/dev/null | awk '{print $4; exit}')
  [ -n "$HOST_CIDR" ] || log "警告: 无法从 $PARENT 自动探测宿主地址，容器访问宿主主 IP 将不可用"
}

ensure_network() {
  [ -n "$NETWORK" ] || return 0
  count=$(api "$API/networks?filters=%7B%22name%22%3A%5B%22$NETWORK%22%5D%7D" \
    | jq --arg n "$NETWORK" '[.[] | select(.Name==$n)] | length' 2>/dev/null)
  [ -z "$count" ] && count=0
  if [ "$count" = "0" ]; then
    if [ -z "$SUBNET" ] || [ -z "$GATEWAY" ]; then
      log "网络 $NETWORK 不存在，且未提供 SUBNET/GATEWAY，跳过创建"
      return 0
    fi
    log "创建 macvlan 网络: $NETWORK (parent=$PARENT, subnet=$SUBNET)"
    body=$(cat <<JSON
{"Name":"$NETWORK","Driver":"macvlan",
 "Options":{"parent":"$PARENT"},
 "IPAM":{"Driver":"default","Config":[{"Subnet":"$SUBNET","Gateway":"$GATEWAY"}]}}
JSON
)
    api -X POST -H 'Content-Type: application/json' -d "$body" "$API/networks/create" >/dev/null
  fi
}

ensure_shim() {
  if ! ip link show "$SHIM" >/dev/null 2>&1; then
    log "创建 shim: $SHIM (macvlan over $PARENT)"
    ip link add "$SHIM" link "$PARENT" type macvlan mode bridge
  fi
  ip link set "$SHIM" up
  [ -n "$SHIM_IP" ] && ip addr replace "$SHIM_IP" dev "$SHIM"
  if [ -n "$HOST_CIDR" ]; then
    ip addr replace "$HOST_CIDR" dev "$SHIM" 2>/dev/null || true
  fi
}

# 返回所有非 main 的策略路由表（名字或数字都可以）
policy_tables() {
  ip rule show 2>/dev/null \
    | sed -n 's/.*lookup \([^ ]*\).*/\1/p' \
    | grep -vE '^(local|main|default|0|253|254|255)$' \
    | sort -u
}

desired_ips() {
  api "$API/networks" \
    | jq -r --arg parent "$PARENT" --arg net "$NETWORK" \
        '.[] | select(.Driver=="macvlan")
             | select((.Options.parent // "")==$parent)
             | select($net=="" or .Name==$net)
             | .Name' 2>/dev/null \
    | while read -r n; do
        [ -n "$n" ] || continue
        api "$API/containers/json" \
          | jq -r --arg n "$n" '.[] | (.NetworkSettings.Networks[$n].IPAddress // empty)' 2>/dev/null
      done \
    | grep -E '^[0-9]+(\.[0-9]+){3}$' | sort -u
}

routes_in() {
  tbl=$1
  if [ "$tbl" = "main" ]; then
    ip route show dev "$SHIM" 2>/dev/null
  else
    ip route show table "$tbl" dev "$SHIM" 2>/dev/null
  fi | awk '{print $1}' | sed 's#/32$##' | grep -E '^[0-9]+(\.[0-9]+){3}$' | sort -u
}

sync_table() {
  tbl=$1
  have=$(routes_in "$tbl")
  for ip in $want; do
    if ! echo "$have" | grep -qx "$ip"; then
      if [ "$tbl" = "main" ]; then
        ip route add "$ip/32" dev "$SHIM" 2>/dev/null && log "add(main) $ip/32"
      else
        ip route add "$ip/32" dev "$SHIM" table "$tbl" 2>/dev/null && log "add($tbl) $ip/32"
      fi
    fi
  done
  for ip in $have; do
    if ! echo "$want" | grep -qx "$ip"; then
      if [ "$tbl" = "main" ]; then
        ip route del "$ip/32" dev "$SHIM" 2>/dev/null && log "del(main) $ip/32"
      else
        ip route del "$ip/32" dev "$SHIM" table "$tbl" 2>/dev/null && log "del($tbl) $ip/32"
      fi
    fi
  done
}

resync() {
  want=$(desired_ips) || return 0
  sync_table main
  # 策略路由表：源地址为宿主 IP 的回包会走这里
  for tbl in $(policy_tables); do
    sync_table "$tbl"
  done
}

watch_events() {
  while true; do
    curl -sN --unix-socket "$SOCK" \
      "$API/events?filters=%7B%22type%22%3A%5B%22container%22%5D%7D" \
      | while read -r line; do
          case "$line" in
            *'"Action":"start"'*|*'"Action":"die"'*|*'"Action":"destroy"'*|*'"Action":"connect"'*|*'"Action":"disconnect"'*)
              sleep 1; ensure_shim; resync ;;
          esac
        done
    log "event stream 断开，3 秒后重连"
    sleep 3
  done
}

if [ -z "$PARENT" ]; then
  log "错误: 必须设置 PARENT（macvlan 父接口，如 bridge0/br0/eth0）"
  exit 1
fi

log "starting: parent=$PARENT shim=$SHIM network=$NETWORK"

i=0
while [ $i -lt 20 ]; do
  api "$API/version" >/dev/null 2>&1 && break
  log "等待 docker daemon..."
  sleep 3; i=$((i+1))
done

detect_host_cidr
ensure_network
ensure_shim
resync

watch_events &
while true; do
  sleep "$RESYNC_INTERVAL"
  ensure_shim
  resync
done

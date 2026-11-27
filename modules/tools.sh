#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck shell=bash
# modules/tools.sh — 性能与诊断工具
# 覆盖：磁盘基准（fio / dd 兜底）、磁盘延迟（ioping）、网络基准（iperf3）、外网测速（curl / speedtest-cli）、
#       CPU 基准（sysbench / openssl 兜底）、pveperf、ZFS ARC、conntrack、socket 概览、温度、系统概览。
# 约定：外部基准工具缺失时尝试 apt_install 安装，安装失败只报错并返回 1，不中断主程序；
#       基准类动作在 --dry-run 下只打印计划，查询类动作支持 --json（arc/conntrack/sockets/thermal/top）。

# fio 测试文件名（位于用户指定目录，测试结束删除）
_TOOLS_FIO_NAME=".pve-tools-fio.bin"

# ---------------------------------------------------------------------------
# 通用小工具
# ---------------------------------------------------------------------------

# 是否为正整数
tools_is_uint() {
  case "${1:-}" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# 确保外部基准工具可用：缺失时尝试 apt 安装；失败返回 1（调用方决定是否优雅退出）
tools_ensure_tool() {
  local cmd="$1" pkg="${2:-$1}"
  have "$cmd" && return 0
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 缺少 $cmd，演练模式不执行 apt install $pkg"
    return 1
  fi
  if ((PT_OFFLINE)); then
    warn "缺少 $cmd，且当前为离线模式（--offline），无法自动安装"
    return 1
  fi
  warn "缺少 $cmd，尝试安装软件包 $pkg"
  apt_install "$pkg" || true
  if have "$cmd"; then
    ok "已安装 $cmd"
    return 0
  fi
  error "安装 $pkg 失败。可先执行 apt update 后重试，或手动安装：apt install $pkg"
  return 1
}

# 由 1G / 512M 之类的规格换算 MiB（仅供 dd 兜底与空间校验）
tools_size_mib() {
  local spec="${1:-1G}" num unit
  num="${spec//[!0-9]/}"
  unit="${spec//[0-9]/}"
  unit="${unit^^}"
  [ -n "$num" ] || num=1
  num=$((10#$num))
  case "$unit" in
    '' | 'M') printf '%s' "$num" ;;
    'G') printf '%s' "$((num * 1024))" ;;
    'T') printf '%s' "$((num * 1024 * 1024))" ;;
    'K') [ "$num" -ge 1024 ] && printf '%s' "$((num / 1024))" || printf '1' ;;
    *) printf '%s' "$num" ;;
  esac
}

# 字节/秒 -> MB/s（十进制，1 MB = 1000000 字节）
tools_mb_s() {
  awk -v b="${1:-0}" 'BEGIN{ if (b + 0 < 0) b = 0; printf "%.2f", (b + 0) / 1000000 }'
}

# ---------------------------------------------------------------------------
# 磁盘基准
# ---------------------------------------------------------------------------

# 执行一次 fio 作业，输出 fio 文本报告
# $1 文件 $2 作业名 $3 rw 模式 $4 块大小 $5 队列深度 $6 时长 $7 是否限时(0/1) $8 文件大小
tools_fio_exec() {
  local file="$1" name="$2" rw="$3" bs="$4" depth="$5" runtime="$6" tb="$7" size="$8"
  local -a args=(
    --name="$name" --filename="$file" --rw="$rw" --bs="$bs"
    --ioengine=libaio --iodepth="$depth" --numjobs=1 --direct=1
    --group_reporting --size="$size" --output-format=normal
  )
  # 随机项按时间跑（含预热）；顺序项跑完指定大小即结束
  if [ "$tb" = "1" ]; then
    args+=(--time_based --runtime="$runtime" --ramp_time=2)
  fi
  fio "${args[@]}" 2>/dev/null
}

# 解析 fio 文本报告：输出 "带宽MB/s<TAB>IOPS<TAB>平均延迟ms"（解析失败时输出 0/0/-）
tools_fio_metrics() {
  local out line iops bw lat latline unit avg
  out="$(cat)"
  bw="0"
  iops="0"
  lat="-"
  line="$(printf '%s\n' "$out" | grep -E '^[[:space:]]*(read|write):[[:space:]]*IOPS=' | head -n1)"
  if [ -n "$line" ]; then
    if [[ "$line" =~ IOPS=([0-9.]+)([kKmM]?) ]]; then
      iops="$(awk -v v="${BASH_REMATCH[1]}" -v u="${BASH_REMATCH[2]}" 'BEGIN{
        m = 1
        if (u == "k" || u == "K") m = 1000
        else if (u == "m" || u == "M") m = 1000000
        printf "%.0f", (v + 0) * m
      }')"
    fi
    if [[ "$line" =~ BW=([0-9.]+)([KMGT]?)i?B/s ]]; then
      bw="$(awk -v v="${BASH_REMATCH[1]}" -v u="${BASH_REMATCH[2]}" 'BEGIN{
        m = 1
        if (u == "K") m = 1024
        else if (u == "M") m = 1048576
        else if (u == "G") m = 1073741824
        else if (u == "T") m = 1099511627776
        printf "%.2f", ((v + 0) * m) / 1000000
      }')"
    fi
    latline="$(printf '%s\n' "$out" | grep -E '^[[:space:]]*(clat|lat) \(' | head -n1)"
    if [ -n "$latline" ]; then
      case "$latline" in
        *'(msec)'*) unit="msec" ;;
        *'(usec)'*) unit="usec" ;;
        *'(nsec)'*) unit="nsec" ;;
        *) unit="" ;;
      esac
      avg="$(printf '%s' "$latline" | sed -n 's/.*avg=\([0-9.]*\).*/\1/p')"
      if [ -n "$unit" ] && [ -n "$avg" ]; then
        lat="$(awk -v v="$avg" -v u="$unit" 'BEGIN{
          if (u == "usec") v = v / 1000
          else if (u == "nsec") v = v / 1000000
          printf "%.2f", v + 0
        }')"
      fi
    fi
  fi
  printf '%s\t%s\t%s' "$bw" "$iops" "$lat"
}

# 打印一行磁盘基准结果（供 print_table 使用）
tools_disk_row() {
  local label="$1" rw="$2" bs="$3" depth="$4" tb="$5" file="$6" size="$7" runtime="$8"
  local out metrics
  out="$(tools_fio_exec "$file" "job-$rw" "$rw" "$bs" "$depth" "$runtime" "$tb" "$size")"
  if [ -z "$out" ]; then
    printf '%s\t-\t-\t-\n' "$label"
    return 1
  fi
  metrics="$(printf '%s\n' "$out" | tools_fio_metrics)"
  printf '%s\t%s\n' "$label" "$metrics"
}

# dd 兜底：仅顺序读写，写用 oflag=direct，读前尝试清理页缓存（需 root）
tools_dd_disk_bench() {
  local dir="$1" size="$2"
  local file="$dir/$_TOOLS_FIO_NAME"
  local count t0 t1 ms write_bw read_bw
  count="$(tools_size_mib "$size")"

  ui_section "dd 兜底测试（顺序读写）"
  info "写入 ${count} MiB 到 $file（oflag=direct）"
  t0="$(date +%s%N 2>/dev/null || echo 0)"
  if ! dd if=/dev/zero of="$file" bs=1M count="$count" oflag=direct status=none 2>/dev/null; then
    error "dd 写测试失败（文件系统可能不支持 O_DIRECT）"
    rm -f "$file" 2>/dev/null || true
    return 1
  fi
  t1="$(date +%s%N 2>/dev/null || echo 0)"
  ms=$(((t1 - t0) / 1000000))
  [ "$ms" -gt 0 ] || ms=1
  write_bw="$(awk -v m="$count" -v t="$ms" 'BEGIN{ printf "%.2f", (m * 1024) / (t / 1000) }')"

  sync 2>/dev/null || true
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    if [ -w "$(pt_path /proc/sys/vm/drop_caches)" ]; then
      printf '3' >"$(pt_path /proc/sys/vm/drop_caches)" 2>/dev/null || warn "清理页缓存失败"
    else
      warn "无法写入 drop_caches，读测试可能受页缓存影响"
    fi
  else
    warn "非 root：未清理页缓存，读测试结果可能明显偏高"
  fi

  info "读取 $file（iflag=direct）"
  t0="$(date +%s%N 2>/dev/null || echo 0)"
  if ! dd if="$file" of=/dev/null bs=1M iflag=direct status=none 2>/dev/null; then
    error "dd 读测试失败"
    rm -f "$file" 2>/dev/null || true
    return 1
  fi
  t1="$(date +%s%N 2>/dev/null || echo 0)"
  ms=$(((t1 - t0) / 1000000))
  [ "$ms" -gt 0 ] || ms=1
  read_bw="$(awk -v m="$count" -v t="$ms" 'BEGIN{ printf "%.2f", (m * 1024) / (t / 1000) }')"

  rm -f "$file" 2>/dev/null || true

  {
    printf '项目\t带宽(MB/s)\t说明\n'
    printf '顺序写 1M\t%s\tbs=1M oflag=direct（%s MiB）\n' "$write_bw" "$count"
    printf '顺序读 1M\t%s\tbs=1M iflag=direct（读前已尝试 drop_caches）\n' "$read_bw"
    printf '随机读写\t-\t需 fio（apt install fio 后重试）\n'
  } | print_table
  ui_note "dd 结果受文件系统、预分配与页缓存影响较大，仅作粗略参考。"
}

tools_disk_bench() {
  local path="/var/lib/vz" size="1G" runtime=30 pos=0
  while (($# > 0)); do
    case "$1" in
      --path)
        path="${2:-}"
        shift 2 2>/dev/null || shift
        ;;
      --size)
        size="${2:-1G}"
        shift 2 2>/dev/null || shift
        ;;
      --runtime)
        runtime="${2:-30}"
        shift 2 2>/dev/null || shift
        ;;
      -h | --help)
        tools_usage
        return 0
        ;;
      -*)
        error "未知参数：$1"
        tools_usage
        return 2
        ;;
      *)
        # 顺序参数：目录 大小 时长
        pos=$((pos + 1))
        case "$pos" in
          1) path="$1" ;;
          2) size="$1" ;;
          3) runtime="$1" ;;
          *)
            error "多余参数：$1"
            return 2
            ;;
        esac
        shift
        ;;
    esac
  done

  case "$runtime" in
    '' | *[!0-9]*)
      error "--runtime 需要整数秒（例如 30）"
      return 2
      ;;
  esac
  [ "$runtime" -ge 5 ] || runtime=5
  [ "$runtime" -le 600 ] || runtime=600

  case "$size" in
    *[0-9]*) ;;
    *)
      error "--size 非法：$size（示例 1G / 512M）"
      return 2
      ;;
  esac
  case "$size" in
    *[!0-9kKmMgGtT]*)
      error "--size 非法：$size（示例 1G / 512M）"
      return 2
      ;;
  esac

  [ -n "$path" ] || {
    error "请指定测试目录：--path /var/lib/vz"
    return 2
  }
  [ -d "$path" ] || {
    error "目录不存在：$path"
    return 1
  }
  [ -w "$path" ] || {
    error "目录不可写（需要 root）：$path"
    return 1
  }

  local need_mib avail_kb need_kb
  need_mib="$(tools_size_mib "$size")"
  if [ "$need_mib" -lt 1 ]; then
    error "--size 至少 1M（当前解析为 ${need_mib} MiB）"
    return 2
  fi
  need_kb=$((need_mib * 1024))
  avail_kb="$(df -Pk "$path" 2>/dev/null | awk 'NR==2{print $4}')"
  tools_is_uint "$avail_kb" || avail_kb=0
  if [ "$avail_kb" -gt 0 ] && [ "$avail_kb" -lt "$need_kb" ]; then
    error "可用空间不足：需要 ${need_mib} MiB，$path 仅剩 $((avail_kb / 1024)) MiB"
    return 1
  fi

  ui_section "磁盘基准"
  ui_kv "测试目录" "$path"
  ui_kv "文件大小" "$size（${need_mib} MiB）"
  ui_kv "随机测试时长" "${runtime}s"
  if [ "$avail_kb" -gt 0 ]; then
    ui_kv "可用空间" "$((avail_kb / 1024)) MiB"
  else
    ui_kv "可用空间" "未知（无法读取 df）"
  fi

  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 将在 $path 创建临时文件 $_TOOLS_FIO_NAME 并执行顺序/随机读写测试，结束后删除。"
    return 0
  fi

  local file="$path/$_TOOLS_FIO_NAME"
  rm -f "$file" 2>/dev/null || true

  if have fio || tools_ensure_tool fio fio; then
    info "使用 fio 测试（临时文件：$file）"
    {
      printf '项目\t带宽(MB/s)\tIOPS\t平均延迟(ms)\n'
      tools_disk_row "顺序写 1M" write 1M 8 0 "$file" "$size" "$runtime"
      tools_disk_row "顺序读 1M" read 1M 8 0 "$file" "$size" "$runtime"
      tools_disk_row "随机读 4K" randread 4k 32 1 "$file" "$size" "$runtime"
      tools_disk_row "随机写 4K" randwrite 4k 32 1 "$file" "$size" "$runtime"
    } | print_table
    rm -f "$file" 2>/dev/null || true
    ui_note "fio 参数：libaio / direct=1 / numjobs=1；随机项 iodepth=32、含 2s 预热。"
    ui_note "某项显示 - 表示该作业执行失败，可手动运行 fio 查看具体报错。"
    ui_note "结果受存储介质、RAID/ZFS 布局与当前负载影响，建议在业务低峰期测试。"
    ok "磁盘基准完成"
    return 0
  fi

  warn "fio 不可用，改用 dd 兜底（仅顺序读写）"
  tools_dd_disk_bench "$path" "$size"
}

# 磁盘 4K 随机延迟
tools_ioping() {
  local path="/var/lib/vz" count=5 pos=0
  while (($# > 0)); do
    case "$1" in
      --path)
        path="${2:-}"
        shift 2 2>/dev/null || shift
        ;;
      --count)
        count="${2:-5}"
        shift 2 2>/dev/null || shift
        ;;
      -h | --help)
        tools_usage
        return 0
        ;;
      -*)
        error "未知参数：$1"
        return 2
        ;;
      *)
        pos=$((pos + 1))
        case "$pos" in
          1) path="$1" ;;
          2) count="$1" ;;
          *)
            error "多余参数：$1"
            return 2
            ;;
        esac
        shift
        ;;
    esac
  done
  tools_is_uint "$count" || {
    error "--count 需要整数"
    return 2
  }
  [ "$count" -ge 1 ] || count=1
  [ "$count" -le 100 ] || count=100
  [ -d "$path" ] || {
    error "目录不存在：$path"
    return 1
  }
  ui_section "磁盘 4K 随机延迟（ioping）"
  ui_kv "目标" "$path"
  ui_kv "请求数" "$count"
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] ioping -c $count -s 4k $path"
    return 0
  fi
  tools_ensure_tool ioping ioping || return 1
  run_live ioping -c "$count" -s 4k "$path"
}

# ---------------------------------------------------------------------------
# 网络基准
# ---------------------------------------------------------------------------
tools_net_bench() {
  local host="" dur=10 reverse=0 pos=0
  while (($# > 0)); do
    case "$1" in
      --host)
        host="${2:-}"
        shift 2 2>/dev/null || shift
        ;;
      --time)
        dur="${2:-10}"
        shift 2 2>/dev/null || shift
        ;;
      --reverse)
        reverse=1
        shift
        ;;
      -h | --help)
        tools_usage
        return 0
        ;;
      -*)
        error "未知参数：$1"
        return 2
        ;;
      *)
        pos=$((pos + 1))
        case "$pos" in
          1) host="$1" ;;
          2) dur="$1" ;;
          *)
            error "多余参数：$1"
            return 2
            ;;
        esac
        shift
        ;;
    esac
  done

  case "$host" in
    -*)
      error "服务端地址非法：$host"
      return 2
      ;;
  esac
  if [ -z "$host" ] && is_tty; then
    host="$(prompt_text "iperf3 服务端 IP/域名" "")"
  fi
  if [ -z "$host" ]; then
    error "未指定服务端：--host <IP>"
    ui_note "先在服务端执行：iperf3 -s（默认监听 5201/TCP）"
    ui_note "再执行：pve-tools tools net-bench --host <服务端IP> [--time 10] [--reverse]"
    return 2
  fi

  tools_is_uint "$dur" || {
    error "--time 需要整数秒"
    return 2
  }
  [ "$dur" -ge 1 ] || dur=1
  [ "$dur" -le 300 ] || dur=300

  ui_section "iperf3 带宽测试"
  ui_kv "服务端" "$host"
  ui_kv "时长" "${dur}s"
  ui_kv "方向" "$([ "$reverse" = "1" ] && echo '服务端 -> 本机（-R）' || echo '本机 -> 服务端')"
  ui_note "服务端需已运行：iperf3 -s"
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] iperf3 -c $host -t $dur -f m $([ "$reverse" = "1" ] && echo '-R')"
    return 0
  fi

  tools_ensure_tool iperf3 iperf3 || return 1

  local -a args=(-c "$host" -t "$dur" -f m)
  [ "$reverse" = "1" ] && args+=(-R)
  if ! run_live iperf3 "${args[@]}"; then
    error "iperf3 测试失败：请确认服务端已启动 iperf3 -s 且 5201/TCP 可达"
    return 1
  fi
}

# ---------------------------------------------------------------------------
# 外网测速
# ---------------------------------------------------------------------------
tools_internet_speed() {
  local url="" use_speedtest=0 offline=0
  while (($# > 0)); do
    case "$1" in
      --url)
        url="${2:-}"
        shift 2 2>/dev/null || shift
        ;;
      --speedtest)
        use_speedtest=1
        shift
        ;;
      --offline)
        offline=1
        shift
        ;;
      -h | --help)
        tools_usage
        return 0
        ;;
      -*)
        error "未知参数：$1"
        return 2
        ;;
      *)
        url="$1"
        shift
        ;;
    esac
  done

  if ((offline || PT_OFFLINE)); then
    warn "离线模式，跳过外网测速"
    return 0
  fi

  if ((PT_DRY_RUN)); then
    if ((use_speedtest)); then
      ui_note "[dry-run] speedtest --simple"
    else
      ui_note "[dry-run] curl -o /dev/null 下载 ${url:-https://speed.cloudflare.com/__down?bytes=104857600}"
    fi
    return 0
  fi

  if ((use_speedtest)); then
    local st=""
    local c
    for c in speedtest speedtest-cli; do
      if have "$c"; then
        st="$c"
        break
      fi
    done
    if [ -z "$st" ]; then
      tools_ensure_tool speedtest-cli speedtest-cli || true
      for c in speedtest speedtest-cli; do
        if have "$c"; then
          st="$c"
          break
        fi
      done
    fi
    if [ -z "$st" ]; then
      error "speedtest-cli 不可用，无法使用 Ookla/Speedtest 测速"
      return 1
    fi
    ui_section "外网测速（$st）"
    run_live "$st" --simple || {
      error "speedtest 执行失败（可能被墙或脚本无权限访问测速节点）"
      return 1
    }
    return 0
  fi

  tools_ensure_tool curl curl || return 1

  local -a urls=()
  if [ -n "$url" ]; then
    urls=("$url")
  else
    urls=(
      "https://speed.cloudflare.com/__down?bytes=104857600"
      "http://speedtest.tele2.net/100MB.zip"
    )
  fi

  ui_section "外网下载测速"
  ui_note "默认使用 Cloudflare 100MiB 测试源，失败时回退 tele2；结果为单线程 HTTP 下载速度。"

  local u out speed bytes total rc=1
  local mbps mbs
  for u in "${urls[@]}"; do
    info "测试 URL：$u"
    if ! out="$(curl -sS -L --max-time 180 -o /dev/null \
      -w '%{speed_download} %{size_download} %{time_total}' "$u" 2>/dev/null)"; then
      warn "下载失败或超时：$u"
      continue
    fi
    read -r speed bytes total <<<"$out"
    speed="$(awk -v s="${speed:-0}" 'BEGIN{ if (s + 0 < 0) s = 0; printf "%.0f", s + 0 }')"
    bytes="${bytes:-0}"
    total="${total:-0}"
    if [ "$speed" -le 0 ] && awk -v s="$bytes" -v t="$total" 'BEGIN{exit !((s + 0) > 0 && (t + 0) > 0)}'; then
      speed="$(awk -v s="$bytes" -v t="$total" 'BEGIN{ printf "%.0f", (s + 0) / (t + 0) }')"
    fi
    if [ "$speed" -le 0 ]; then
      warn "下载速度解析失败：$u"
      continue
    fi
    mbps="$(awk -v s="$speed" 'BEGIN{ printf "%.2f", (s * 8) / 1000000 }')"
    mbs="$(tools_mb_s "$speed")"
    rc=0
    {
      printf '指标\t数值\n'
      printf '下载源\t%s\n' "$u"
      printf '下载量\t%s\n' "$(human_bytes "$bytes")"
      printf '耗时\t%s s\n' "$total"
      printf '速度\t%s MB/s\n' "$mbs"
      printf '带宽\t%s Mbps\n' "$mbps"
    } | print_table
    ui_note "换算：1 MB/s = 8 Mbps；运营商标称带宽通常为 Mbps。"
    break
  done

  if ((rc != 0)); then
    error "所有测速源均不可达（网络受限或 URL 失效），可用 --url 指定自定义下载源"
    return 1
  fi
}

# ---------------------------------------------------------------------------
# CPU 基准
# ---------------------------------------------------------------------------
tools_cpu_bench() {
  local secs=10
  while (($# > 0)); do
    case "$1" in
      --seconds)
        secs="${2:-10}"
        shift 2 2>/dev/null || shift
        ;;
      -h | --help)
        tools_usage
        return 0
        ;;
      -*)
        error "未知参数：$1"
        return 2
        ;;
      *)
        secs="$1"
        shift
        ;;
    esac
  done
  tools_is_uint "$secs" || {
    error "--seconds 需要整数秒"
    return 2
  }
  [ "$secs" -ge 1 ] || secs=1
  [ "$secs" -le 300 ] || secs=300

  local threads
  threads="$(nproc 2>/dev/null || echo 1)"

  ui_section "CPU 基准"
  ui_kv "线程数" "$threads"
  ui_kv "时长" "${secs}s"

  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] sysbench cpu --threads=$threads --time=$secs run"
    return 0
  fi

  if have sysbench || tools_ensure_tool sysbench sysbench; then
    local out eps total
    info "运行 sysbench cpu ..."
    out="$(sysbench cpu --threads="$threads" --time="$secs" run 2>&1)" || true
    eps="$(printf '%s\n' "$out" | sed -n 's/.*events per second:[[:space:]]*\([0-9.]*\).*/\1/p' | head -n1)"
    total="$(printf '%s\n' "$out" | sed -n 's/.*total number of events:[[:space:]]*\([0-9]*\).*/\1/p' | head -n1)"
    if [ -z "$eps" ]; then
      error "无法解析 sysbench 输出，以下为原始输出："
      printf '%s\n' "$out" | tail -n 25
      return 1
    fi
    {
      printf '指标\t数值\n'
      printf '线程数\t%s\n' "$threads"
      printf '测试时长\t%s s\n' "$secs"
      printf 'events/s\t%s\n' "$eps"
      printf '总事件数\t%s\n' "${total:-未知}"
    } | print_table
    ui_note "events/s 越高越好；与 CPU 型号、频率、当前负载相关，需同机纵向对比才有意义。"
    ok "CPU 基准完成"
    return 0
  fi

  warn "sysbench 不可用，改用 openssl speed 兜底（sha256）"
  if ! have openssl; then
    error "openssl 不可用，无法进行 CPU 基准"
    return 1
  fi
  local out last ops
  out="$(openssl speed -seconds "$secs" -evp sha256 2>/dev/null)" || {
    error "openssl speed 执行失败"
    return 1
  }
  printf '%s\n' "$out" | tail -n 12
  last="$(printf '%s\n' "$out" | awk '$1=="sha256"{v=$NF} END{print v}')"
  if [ -n "$last" ]; then
    ops="$(awk -v v="$last" 'BEGIN{
      gsub(/k$/, "", v)
      printf "%.0f", ((v + 0) * 1000) / 16384
    }')"
    ui_section "openssl sha256（16KB 块）"
    ui_kv "约" "${ops} 次/秒"
  fi
  ui_note "上面表格为 openssl 原始输出（单位：1000 字节/秒）；该兜底仅作相对参考。"
}

# ---------------------------------------------------------------------------
# pveperf
# ---------------------------------------------------------------------------
tools_pveperf() {
  local path="${1:-}"
  if [ "$path" = "-h" ] || [ "$path" = "--help" ]; then
    tools_usage
    return 0
  fi
  if ! have pveperf; then
    error "未找到 pveperf。它由 pve-manager 提供，正常 PVE 环境应自带。"
    ui_note "可检查：dpkg -l pve-manager；若确未安装，请勿在宿主机上随意重装 PVE 组件。"
    return 1
  fi
  ui_section "pveperf"
  if [ -n "$path" ]; then
    ui_kv "测试路径" "$path"
  else
    ui_kv "测试路径" "默认（/）"
  fi
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] pveperf ${path}"
    return 0
  fi
  if [ -n "$path" ]; then
    run_live pveperf "$path" || return 1
  else
    run_live pveperf || return 1
  fi
  ui_note "pveperf 输出中的 FSYNCS（每秒 fsync 数）与磁盘同步性能最相关，数值越高越好。"
}

# ---------------------------------------------------------------------------
# ZFS ARC
# ---------------------------------------------------------------------------
tools_kstat() {
  local file="$1" key="$2"
  awk -v k="$key" '$1 == k {print $3; exit}' "$file" 2>/dev/null
}

tools_arc() {
  local f
  f="$(pt_path /proc/spl/kstat/zfs/arcstats)"
  if [ ! -r "$f" ]; then
    if ((PT_JSON)); then
      printf '{"zfs": false, "reason": "arcstats 不可读"}\n'
    else
      warn "未检测到 ZFS ARC（$f 不可读），当前系统可能未使用 ZFS"
      ui_note "若使用 ZFS，请确认 zfs 内核模块已加载：lsmod | grep zfs"
    fi
    return 0
  fi

  local size c cmax hits misses l2size l2hits l2misses
  size="$(tools_kstat "$f" size)"
  c="$(tools_kstat "$f" c)"
  cmax="$(tools_kstat "$f" c_max)"
  hits="$(tools_kstat "$f" hits)"
  misses="$(tools_kstat "$f" misses)"
  l2size="$(tools_kstat "$f" l2_size)"
  l2hits="$(tools_kstat "$f" l2_hits)"
  l2misses="$(tools_kstat "$f" l2_misses)"

  local rate="" l2rate=""
  rate="$(awk -v h="${hits:-0}" -v m="${misses:-0}" 'BEGIN{
    t = h + m
    if (t > 0) printf "%.2f", h * 100 / t
    else printf "0.00"
  }')"
  if [ -n "$l2size" ] && [ "$l2size" -gt 0 ] 2>/dev/null; then
    l2rate="$(awk -v h="${l2hits:-0}" -v m="${l2misses:-0}" 'BEGIN{
      t = h + m
      if (t > 0) printf "%.2f", h * 100 / t
      else printf "0.00"
    }')"
  fi

  local mem_pct=""
  local mem_total
  mem_total="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null)"
  if tools_is_uint "$mem_total" && [ "$mem_total" -gt 0 ] && tools_is_uint "$size"; then
    mem_pct="$(awk -v a="$size" -v b="$((mem_total * 1024))" 'BEGIN{ printf "%.1f", a * 100 / b }')"
  fi

  if ((PT_JSON)); then
    printf '{"zfs": true, %s, %s, %s, %s, %s, %s' \
      "$(jnum size_bytes "${size:-0}")" "$(jnum target_bytes "${c:-0}")" \
      "$(jnum max_bytes "${cmax:-0}")" "$(jnum hits "${hits:-0}")" \
      "$(jnum misses "${misses:-0}")" "$(jnum hit_rate_pct "$rate")"
    if [ -n "$l2rate" ]; then
      printf ', %s, %s' "$(jnum l2_size_bytes "${l2size:-0}")" "$(jnum l2_hit_rate_pct "$l2rate")"
    fi
    printf '}\n'
    return 0
  fi

  ui_section "ZFS ARC 统计"
  {
    printf '指标\t数值\n'
    printf 'ARC 大小\t%s（%s 字节）\n' "$(human_bytes "${size:-0}")" "${size:-0}"
    printf '目标大小 c\t%s\n' "$(human_bytes "${c:-0}")"
    printf '上限 c_max\t%s\n' "$(human_bytes "${cmax:-0}")"
    printf '命中次数\t%s\n' "${hits:-0}"
    printf '未命中次数\t%s\n' "${misses:-0}"
    printf '命中率\t%s%%\n' "$rate"
  } | print_table
  if [ -n "$mem_pct" ]; then
    ui_kv "占物理内存" "${mem_pct}%"
  fi
  if [ -n "$l2rate" ]; then
    ui_kv "L2 ARC" "$(human_bytes "${l2size:-0}") · 命中率 ${l2rate}%"
  fi
  if [ $((hits + misses)) -gt 0 ] 2>/dev/null; then
    ui_note "命中率长期偏低（<90%）通常意味着 ARC 偏小或访问模式随机；可结合 arc_summary 进一步分析。"
  else
    ui_note "尚无 ARC 访问统计（系统可能未使用 ZFS，或刚启动且没有池活动）。"
  fi
}

# ---------------------------------------------------------------------------
# 连接跟踪
# ---------------------------------------------------------------------------
tools_conntrack() {
  local top=10
  while (($# > 0)); do
    case "$1" in
      --top)
        top="${2:-10}"
        shift 2 2>/dev/null || shift
        ;;
      -h | --help)
        tools_usage
        return 0
        ;;
      -*)
        error "未知参数：$1"
        return 2
        ;;
      *)
        top="$1"
        shift
        ;;
    esac
  done
  tools_is_uint "$top" || {
    error "--top 需要整数"
    return 2
  }
  [ "$top" -ge 1 ] || top=1
  [ "$top" -le 100 ] || top=100

  if ! have conntrack; then
    if ((PT_DRY_RUN)); then
      ui_note "[dry-run] 缺少 conntrack，演练模式不安装；该动作需要 conntrack 才能统计连接跟踪"
      return 0
    fi
    warn "未安装 conntrack（连接跟踪查看工具）"
    if ! confirm "是否安装 conntrack？" y; then
      ui_note "可手动安装：apt install conntrack"
      return 1
    fi
    tools_ensure_tool conntrack conntrack || {
      ui_note "可手动安装：apt install conntrack"
      return 1
    }
  fi

  local tmp total max used_pct=""
  tmp="$(mktemp "${TMPDIR:-/tmp}/pve-tools.ct.XXXXXX" 2>/dev/null)" || {
    error "无法创建临时文件"
    return 1
  }
  if ! conntrack -L >"$tmp" 2>/dev/null; then
    warn "conntrack -L 执行失败（可能 nf_conntrack 模块未加载或无权限）"
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  total="$(wc -l <"$tmp" 2>/dev/null | tr -d ' ')"
  tools_is_uint "$total" || total=0
  max="$(cat "$(pt_path /proc/sys/net/netfilter/nf_conntrack_max)" 2>/dev/null)"
  if tools_is_uint "$max" && [ "$max" -gt 0 ]; then
    used_pct="$(awk -v n="$total" -v m="$max" 'BEGIN{ printf "%.1f", n * 100 / m }')"
  fi

  if ((PT_JSON)); then
    printf '{"total": %s, "max": %s, "used_pct": %s, "top": [' \
      "$total" "${max:-0}" "${used_pct:-0}"
    local first=1 dst cnt pct
    while IFS=$'\t' read -r dst cnt; do
      [ -n "$dst" ] || continue
      if ((first)); then first=0; else printf ', '; fi
      pct="$(awk -v n="$cnt" -v t="$total" 'BEGIN{ if (t > 0) printf "%.1f", n * 100 / t; else printf "0.0" }')"
      printf '{%s, %s, %s}' "$(jstr dst "$dst")" "$(jnum count "$cnt")" "$(jnum pct "$pct")"
    done < <(awk '{for (i = 1; i <= NF; i++) if ($i ~ /^dst=/) { sub(/^dst=/, "", $i); print $i }}' "$tmp" |
      sort | uniq -c | sort -rn | head -n "$top" | awk '{print $2 "\t" $1}')
    printf ']}\n'
    rm -f "$tmp" 2>/dev/null || true
    return 0
  fi

  ui_section "连接跟踪（conntrack）"
  ui_kv "当前条目" "$total"
  if [ -n "$max" ]; then
    ui_kv "上限" "$max（已用 ${used_pct}%）"
    if [ -n "$used_pct" ] && awk -v p="$used_pct" 'BEGIN{exit !(p >= 80)}'; then
      warn "连接跟踪表使用率较高（${used_pct}%），可能出现丢包：考虑调大 nf_conntrack_max"
    fi
  fi

  ui_section "Top $top 目的地址"
  local dst2 cnt2 pct2
  {
    printf '目的地址\t连接数\t占比\n'
    while IFS=$'\t' read -r dst2 cnt2; do
      [ -n "$dst2" ] || continue
      pct2="$(awk -v n="$cnt2" -v t="$total" 'BEGIN{ if (t > 0) printf "%.1f", n * 100 / t; else printf "0.0" }')"
      printf '%s\t%s\t%s%%\n' "$dst2" "$cnt2" "$pct2"
    done < <(awk '{for (i = 1; i <= NF; i++) if ($i ~ /^dst=/) { sub(/^dst=/, "", $i); print $i }}' "$tmp" |
      sort | uniq -c | sort -rn | head -n "$top" | awk '{print $2 "\t" $1}')
  } | print_table

  rm -f "$tmp" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# socket 概览
# ---------------------------------------------------------------------------
tools_sockets() {
  if ! have ss; then
    error "缺少 ss 命令（iproute2），无法查看 socket"
    return 1
  fi

  local listen tcp_total tcp_est tcp_tw
  listen="$(ss -lnt 2>/dev/null | tail -n +2 | grep -c . || true)"
  tcp_total="$(ss -tan 2>/dev/null | tail -n +2 | grep -c . || true)"
  tcp_est="$(ss -tan state established 2>/dev/null | tail -n +2 | grep -c . || true)"
  tcp_tw="$(ss -tan state time-wait 2>/dev/null | tail -n +2 | grep -c . || true)"

  if ((PT_JSON)); then
    printf '{"listening": %s, "tcp_total": %s, "tcp_established": %s, "tcp_time_wait": %s}\n' \
      "${listen:-0}" "${tcp_total:-0}" "${tcp_est:-0}" "${tcp_tw:-0}"
    return 0
  fi

  ui_section "socket 摘要（ss -s）"
  ss -s 2>/dev/null || warn "ss -s 执行失败"

  {
    printf '指标\t数量\n'
    printf '监听端口(TCP)\t%s\n' "${listen:-0}"
    printf 'TCP 连接总数\t%s\n' "${tcp_total:-0}"
    printf 'TCP 已建立\t%s\n' "${tcp_est:-0}"
    printf 'TCP TIME-WAIT\t%s\n' "${tcp_tw:-0}"
  } | print_table

  ui_section "监听端口（前 30 行）"
  ss -lntup 2>/dev/null | head -n 30 || warn "ss -lntup 执行失败"
  ui_note "TIME-WAIT 数量长期偏高时，可检查短连接服务与内核 net.ipv4.tcp_tw_reuse 设置。"
}

# ---------------------------------------------------------------------------
# 温度
# ---------------------------------------------------------------------------
# 输出 "名称<TAB>摄氏度"（来自 /sys/class/thermal 与 hwmon）
tools_thermal_zones() {
  local z f t name
  for z in /sys/class/thermal/thermal_zone*; do
    [ -d "$z" ] || continue
    f="$z/temp"
    [ -r "$f" ] || continue
    t="$(cat "$f" 2>/dev/null)"
    tools_is_uint "$t" || continue
    name="$(cat "$z/type" 2>/dev/null || basename "$z")"
    printf '%s\t%s\n' "${name:-$z}" "$((t / 1000))"
  done
  for f in /sys/class/hwmon/hwmon*/temp*_input; do
    [ -r "$f" ] || continue
    t="$(cat "$f" 2>/dev/null)"
    tools_is_uint "$t" || continue
    printf '%s\t%s\n' "$(basename "$(dirname "$f")")/$(basename "$f")" "$((t / 1000))"
  done
}

tools_thermal() {
  local -a rows=()
  local line name temp first=1

  if have sensors; then
    if ((PT_JSON)); then
      local text
      text="$(sensors 2>/dev/null)"
      printf '{"source": "sensors", "output": "%s"}\n' "$(json_escape "$text")"
      return 0
    fi
    ui_section "温度与风扇（sensors）"
    sensors 2>/dev/null || warn "sensors 执行失败"
    ui_note "若输出为空，可能需要执行 sensors-detect 加载对应内核模块。"
    return 0
  fi

  while IFS=$'\t' read -r name temp; do
    [ -n "$name" ] || continue
    rows+=("$name"$'\t'"$temp")
  done < <(tools_thermal_zones)

  if ((${#rows[@]} == 0)); then
    if ((PT_JSON)); then
      printf '{"source": "none", "zones": []}\n'
    else
      warn "未检测到温度传感器（无 sensors，且 /sys/class/thermal 无可读温度）"
      ui_note "可安装 lm-sensors：apt install lm-sensors && sensors-detect"
    fi
    return 1
  fi

  if ((PT_JSON)); then
    printf '{"source": "sysfs", "zones": ['
    for line in "${rows[@]}"; do
      if ((first)); then first=0; else printf ', '; fi
      printf '{%s, %s}' \
        "$(jstr name "${line%%$'\t'*}")" "$(jnum temp_c "${line##*$'\t'}")"
    done
    printf ']}\n'
    return 0
  fi

  ui_section "温度（/sys/class/thermal 与 hwmon）"
  {
    printf '传感器\t温度(°C)\n'
    for line in "${rows[@]}"; do
      printf '%s\t%s\n' "${line%%$'\t'*}" "${line##*$'\t'}"
    done
  } | print_table
  ui_note "安装 lm-sensors 可获得更完整的 CPU/主板/风扇数据。"
}

# ---------------------------------------------------------------------------
# 系统概览
# ---------------------------------------------------------------------------
tools_top() {
  local load1 load5 load15 mem_total mem_avail mem_used mem_pct swap_total swap_used swap_pct
  load1="$(awk '{print $1}' /proc/loadavg 2>/dev/null)"
  load5="$(awk '{print $2}' /proc/loadavg 2>/dev/null)"
  load15="$(awk '{print $3}' /proc/loadavg 2>/dev/null)"
  mem_total="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null)"
  mem_avail="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null)"
  [ -n "$mem_avail" ] || mem_avail="$(awk '/^MemFree:/{print $2}' /proc/meminfo 2>/dev/null)"
  tools_is_uint "$mem_total" || mem_total=0
  tools_is_uint "$mem_avail" || mem_avail=0
  mem_used=$((mem_total - mem_avail))
  [ "$mem_used" -ge 0 ] || mem_used=0
  if [ "$mem_total" -gt 0 ]; then
    mem_pct=$((mem_used * 100 / mem_total))
  else
    mem_pct=0
  fi
  swap_total="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo 2>/dev/null)"
  swap_used=0
  tools_is_uint "$swap_total" || swap_total=0
  if [ "$swap_total" -gt 0 ]; then
    local swap_free
    swap_free="$(awk '/^SwapFree:/{print $2}' /proc/meminfo 2>/dev/null)"
    tools_is_uint "$swap_free" || swap_free=0
    swap_used=$((swap_total - swap_free))
    swap_pct=$((swap_used * 100 / swap_total))
  else
    swap_pct=0
  fi

  local vm avg
  if have vmstat; then
    vm="$(vmstat 1 5 2>/dev/null)"
    avg="$(printf '%s\n' "$vm" | awk '
      NR <= 2 { next }
      NF >= 17 { n++; r += $1; us += $13; sy += $14; id += $15; wa += $16; si += $7; so += $8; bi += $9; bo += $10 }
      END {
        if (n > 0) printf "%.2f %.1f %.1f %.1f %.1f %d %d %d %d", r / n, us / n, sy / n, id / n, wa / n, bi / n, bo / n, si / n, so / n
        else printf "0 0 0 0 0 0 0 0 0"
      }')"
  else
    avg="0 0 0 0 0 0 0 0 0"
  fi
  local r us sy id wa bi bo si so
  read -r r us sy id wa bi bo si so <<<"$avg"

  local cores
  cores="$(nproc 2>/dev/null || echo 1)"

  if ((PT_JSON)); then
    printf '{"timestamp": "%s", "load": {"load1": "%s", "load5": "%s", "load15": "%s", "cores": %s},' \
      "$(json_escape "$(now)")" "${load1:-0}" "${load5:-0}" "${load15:-0}" "$cores"
    printf ' "cpu": {"user_pct": "%s", "sys_pct": "%s", "idle_pct": "%s", "iowait_pct": "%s", "run_queue": "%s"},' \
      "${us:-0}" "${sy:-0}" "${id:-0}" "${wa:-0}" "${r:-0}"
    printf ' "mem": {"total_kb": %s, "used_kb": %s, "used_pct": %s},' \
      "$mem_total" "$mem_used" "$mem_pct"
    printf ' "swap": {"total_kb": %s, "used_pct": %s},' "$swap_total" "$swap_pct"
    printf ' "io": {"bi_kb_s": "%s", "bo_kb_s": "%s", "swap_in_kb_s": "%s", "swap_out_kb_s": "%s"}}\n' \
      "${bi:-0}" "${bo:-0}" "${si:-0}" "${so:-0}"
    return 0
  fi

  ui_section "负载"
  ui_kv "1/5/15 分钟" "${load1:-0} / ${load5:-0} / ${load15:-0}（${cores} 核）"
  ui_kv "运行队列" "${r:-0}（>核数说明 CPU 排队）"

  ui_section "CPU（vmstat 4 次采样平均）"
  {
    printf '指标\t数值\n'
    printf '用户态\t%s%%\n' "${us:-0}"
    printf '内核态\t%s%%\n' "${sy:-0}"
    printf '空闲\t%s%%\n' "${id:-0}"
    printf 'IO 等待\t%s%%\n' "${wa:-0}"
  } | print_table
  if [ -n "$wa" ] && awk -v w="$wa" 'BEGIN{exit !(w >= 20)}'; then
    warn "iowait 较高（${wa}%），存储可能是瓶颈"
  fi

  ui_section "内存"
  {
    printf '指标\t数值\n'
    printf '物理内存\t%s / 已用 %s%%\n' "$(human_bytes $((mem_total * 1024)))" "$mem_pct"
    printf 'Swap\t%s\n' "$([ "$swap_total" -gt 0 ] && human_bytes $((swap_total * 1024)) || echo '未启用')"
    printf 'Swap 已用\t%s%%\n' "$swap_pct"
  } | print_table

  ui_section "磁盘 IO（vmstat 平均）"
  {
    printf '指标\t数值\n'
    printf '块读 bi\t%s KB/s\n' "${bi:-0}"
    printf '块写 bo\t%s KB/s\n' "${bo:-0}"
    printf '换入 si\t%s KB/s\n' "${si:-0}"
    printf '换出 so\t%s KB/s\n' "${so:-0}"
  } | print_table

  ui_section "iostat（前 20 行）"
  if have iostat; then
    iostat -dx 1 2 2>/dev/null | head -n 20 || true
  else
    ui_note "未安装 iostat（sysstat），跳过：apt install sysstat"
  fi
}

# ---------------------------------------------------------------------------
# 用法与菜单
# ---------------------------------------------------------------------------
tools_usage() {
  cat <<'EOF'
用法：pve-tools tools <动作> [参数]

  disk-bench [--path 目录] [--size 1G] [--runtime 30]
        磁盘基准：fio 测顺序读写 1M 与随机读写 4K；无 fio 时用 dd 兜底（仅顺序）
  ioping [--path 目录] [--count 5]
        磁盘 4K 随机延迟（ioping）
  net-bench [--host IP] [--time 10] [--reverse]
        iperf3 带宽测试；服务端需先执行 iperf3 -s
  internet-speed [--url URL] [--speedtest]
        外网下载测速（默认 curl + Cloudflare 100MiB，失败回退 tele2）
  cpu-bench [--seconds 10]
        CPU 基准：sysbench 输出 events/s，缺失时用 openssl speed 兜底
  pveperf [路径]
        PVE 自带综合性能测试
  arc   ZFS ARC 命中率与容量（/proc/spl/kstat/zfs/arcstats）
  conntrack [--top N]
        连接跟踪总数与 Top N 目的地址
  sockets
        socket 摘要与监听端口
  thermal
        温度（sensors 或 /sys/class/thermal）
  top   负载 / CPU / 内存 / 磁盘 IO 概览
  menu  交互菜单

查询类动作支持 --json：arc / conntrack / sockets / thermal / top
外部基准工具（fio/iperf3/sysbench/ioping/speedtest-cli）缺失时会尝试自动安装。

示例（模块级参数直接传递；也支持顺序参数）：
  pve-tools tools disk-bench --path /var/lib/vz --size 1G --runtime 30
  pve-tools tools disk-bench /var/lib/vz 1G 30
  pve-tools tools net-bench --host 192.168.1.10 --time 10
  pve-tools tools ioping /var/lib/vz 5
EOF
}

module_tools_menu() {
  local choice path size rt host secs
  while :; do
    ui_clear
    ui_banner
    ui_kv "主机" "$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)"
    ui_kv "内核" "$(uname -r)"
    ui_kv "负载" "$(awk '{print $1}' /proc/loadavg 2>/dev/null)"
    menu_choice "性能与诊断工具" \
      "1|磁盘基准测试（fio / dd）" \
      "2|磁盘延迟（ioping）" \
      "3|网络带宽（iperf3）" \
      "4|外网测速（curl）" \
      "5|CPU 基准（sysbench）" \
      "6|pveperf 综合性能" \
      "7|ZFS ARC 统计" \
      "8|连接跟踪（conntrack）" \
      "9|socket 概览" \
      "10|温度与风扇" \
      "11|系统概览（负载/内存/IO）" \
      "12|快速诊断（ARC + socket + 温度）"
    choice="$MENU_KEY"
    case "$choice" in
      1)
        path="$(prompt_text "测试目录" "/var/lib/vz")"
        size="$(prompt_text "测试文件大小" "1G")"
        rt="$(prompt_text "随机测试时长（秒）" "30")"
        tools_disk_bench --path "$path" --size "$size" --runtime "$rt"
        pause_enter
        ;;
      2)
        path="$(prompt_text "测试目录" "/var/lib/vz")"
        tools_ioping --path "$path"
        pause_enter
        ;;
      3)
        host="$(prompt_text "iperf3 服务端 IP（服务端执行 iperf3 -s）" "")"
        tools_net_bench --host "$host"
        pause_enter
        ;;
      4) tools_internet_speed; pause_enter ;;
      5)
        secs="$(prompt_text "测试时长（秒）" "10")"
        tools_cpu_bench --seconds "$secs"
        pause_enter
        ;;
      6) tools_pveperf; pause_enter ;;
      7) tools_arc; pause_enter ;;
      8) tools_conntrack; pause_enter ;;
      9) tools_sockets; pause_enter ;;
      10) tools_thermal; pause_enter ;;
      11) tools_top; pause_enter ;;
      12)
        tools_arc
        echo
        tools_sockets
        echo
        tools_thermal
        pause_enter
        ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------
module_tools_run() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    disk-bench | disk) tools_disk_bench "$@" ;;
    ioping | latency) tools_ioping "$@" ;;
    net-bench | net) tools_net_bench "$@" ;;
    internet-speed | speed | internet) tools_internet_speed "$@" ;;
    cpu-bench | cpu) tools_cpu_bench "$@" ;;
    pveperf) tools_pveperf "$@" ;;
    arc) tools_arc "$@" ;;
    conntrack | ct) tools_conntrack "$@" ;;
    sockets | ss) tools_sockets "$@" ;;
    thermal | temps | temperature) tools_thermal "$@" ;;
    top | overview | stat) tools_top "$@" ;;
    menu) module_tools_menu ;;
    help | -h | --help) tools_usage ;;
    *)
      tools_usage
      return 2
      ;;
  esac
}

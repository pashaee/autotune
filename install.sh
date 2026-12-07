#!/bin/bash
# ==============================================================================
# Xray / V2Ray High-Concurrency Kernel & Network Optimizer (Revised)
# Target: 100-400+ concurrent users | TCP + UDP/QUIC (HTTP/3)
# OS: Ubuntu / Debian / CentOS / AlmaLinux / Rocky / Arch / Alpine (OpenRC fallback)
# ==============================================================================

set -e

INSTALL_PATH="/usr/local/bin/xray-autotune.sh"
SERVICE_PATH="/etc/systemd/system/xray-autotune.service"
SYSCTL_FILE="/etc/sysctl.d/99-xray-autotune.conf"
LIMITS_FILE="/etc/security/limits.d/99-xray-nofile.conf"

# ---- 1. Root check ----------------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
    echo -e "\e[1;31m[ERROR] This script must be run as root.\e[0m"
    exit 1
fi

# ---- Detect init system -----------------------------------------------------
HAS_SYSTEMD=0
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    HAS_SYSTEMD=1
fi

echo -e "\e[1;34m[*] Starting Xray/V2Ray Server Optimization Setup...\e[0m"

# ---- 2. Cleanup legacy timers/files -----------------------------------------
echo -e "\e[1;34m[*] Cleaning up legacy autotune timers and conflicting files...\e[0m"
if [ "$HAS_SYSTEMD" -eq 1 ]; then
    systemctl stop    autotune-sysctl.timer autotune-sysctl.service 2>/dev/null || true
    systemctl disable autotune-sysctl.timer autotune-sysctl.service 2>/dev/null || true
    systemctl stop    network-rps.service 2>/dev/null || true
    systemctl disable network-rps.service 2>/dev/null || true
fi
rm -f /etc/systemd/system/autotune-sysctl.timer \
      /etc/systemd/system/autotune-sysctl.service \
      /etc/systemd/system/network-rps.service \
      /etc/cron.d/autotune-sysctl \
      /usr/local/bin/autotune-sysctl.sh \
      /etc/sysctl.d/99-autotune.conf \
      /etc/sysctl.d/99-v2ray-optimize.conf \
      /etc/modules-load.d/autotune.conf 2>/dev/null || true

# ---- 3. Install required utilities (once) -----------------------------------
install_dependencies() {
    local MISSING_PKGS=""
    command -v ethtool >/dev/null 2>&1 || MISSING_PKGS="$MISSING_PKGS ethtool"
    command -v tc      >/dev/null 2>&1 || MISSING_PKGS="$MISSING_PKGS iproute2"
    [ -z "$MISSING_PKGS" ] && return 0

    echo -e "\e[1;33m[*] Installing:$MISSING_PKGS...\e[0m"
    if   command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $MISSING_PKGS || true
    elif command -v dnf     >/dev/null 2>&1; then dnf install -y -q $MISSING_PKGS || true
    elif command -v yum     >/dev/null 2>&1; then yum install -y -q $MISSING_PKGS || true
    elif command -v pacman  >/dev/null 2>&1; then pacman -Sy --noconfirm $MISSING_PKGS || true
    elif command -v apk     >/dev/null 2>&1; then apk add --no-cache $MISSING_PKGS || true
    elif command -v zypper  >/dev/null 2>&1; then zypper install -y $MISSING_PKGS || true
    else echo -e "\e[1;33m[!] Install$MISSING_PKGS manually.\e[0m"; fi
}
install_dependencies

# ---- 4. Load congestion/queue modules (NO nf_conntrack) ---------------------
echo -e "\e[1;34m[*] Loading kernel modules (BBR & FQ)...\e[0m"
modprobe tcp_bbr 2>/dev/null || true
modprobe sch_fq  2>/dev/null || true
cat << 'EOF' > /etc/modules-load.d/xray-autotune.conf
tcp_bbr
sch_fq
EOF

# ---- 5. Safety swap (2GB) if none -------------------------------------------
TOTAL_SWAP_KB=$(awk '/SwapTotal/{print $2}' /proc/meminfo)
if [ "${TOTAL_SWAP_KB:-0}" -eq 0 ]; then
    AVAIL_DISK_GB=$(df -BG / | awk 'NR==2 {gsub("G","",$4); print $4}')
    if [ "${AVAIL_DISK_GB:-0}" -ge 5 ] && [ ! -f /swapfile ]; then
        echo -e "\e[1;34m[*] Creating 2GB safety swapfile...\e[0m"
        fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null
        swapon /swapfile || true
        grep -q "/swapfile" /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
        echo -e "\e[1;32m[OK] 2GB swap activated.\e[0m"
    fi
fi

# ---- 6. Open-files limits (ulimit, PAM, systemd) ----------------------------
echo -e "\e[1;34m[*] Applying file descriptor limits (524288)...\e[0m"
mkdir -p /etc/security/limits.d
cat << 'EOF' > "$LIMITS_FILE"
* soft nofile 524288
* hard nofile 524288
* soft nproc  65535
* hard nproc  65535
root soft nofile 524288
root hard nofile 524288
root soft nproc  65535
root hard nproc  65535
EOF

for PAM in /etc/pam.d/common-session /etc/pam.d/common-session-noninteractive; do
    if [ -f "$PAM" ] && ! grep -q "pam_limits.so" "$PAM"; then
        echo "session required pam_limits.so" >> "$PAM"
    fi
done

for CONF in /etc/systemd/system.conf /etc/systemd/user.conf; do
    if [ -f "$CONF" ]; then
        if grep -q "^#*DefaultLimitNOFILE=" "$CONF"; then
            sed -i 's/^#*DefaultLimitNOFILE=.*/DefaultLimitNOFILE=524288/' "$CONF"
        else
            echo "DefaultLimitNOFILE=524288" >> "$CONF"
        fi
    fi
done
[ "$HAS_SYSTEMD" -eq 1 ] && systemctl daemon-reexec 2>/dev/null || true

# ---- 7. Main boot/runtime tuner script --------------------------------------
cat << 'EOF' > "$INSTALL_PATH"
#!/bin/bash
# Xray kernel/NIC auto-tuner. Runs at boot (oneshot) and on install.
SYSCTL_FILE="/etc/sysctl.d/99-xray-autotune.conf"
LOG_FILE="/var/log/xray-autotune.log"
exec > >(tee -a "${LOG_FILE}") 2>&1
echo "============================================================"
echo "--- $(date): Running Xray Kernel & Hardware Auto-Tuner ---"

# --- Hardware metrics ---
TOTAL_MEM_KB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
TOTAL_MEM_MB=$((TOTAL_MEM_KB / 1024))
CPU_CORES=$(nproc 2>/dev/null || echo 2)

# Robust default-interface detection (looks for the 'dev' keyword, not a fixed field)
DEFAULT_IFACE=$(ip -o route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
[ -z "$DEFAULT_IFACE" ] && DEFAULT_IFACE=$(ip -o route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')

# --- Scale buffers / limits by RAM ---
if   [ "$TOTAL_MEM_MB" -le 2048 ]; then           # <= 2GB  (~100-150 users)
    RMEM_MAX=8388608;  WMEM_MAX=8388608
    SOMAXCONN=32768;   BACKLOG=32768; TW_BUCKETS=32768
    FILE_MAX=524288;   MIN_FREE_KB=32768; ORPHANS=32768
elif [ "$TOTAL_MEM_MB" -le 4096 ]; then           # 2-4GB   (~150-250 users)
    RMEM_MAX=16777216; WMEM_MAX=16777216
    SOMAXCONN=49152;   BACKLOG=49152; TW_BUCKETS=49152
    FILE_MAX=1048576;  MIN_FREE_KB=49152; ORPHANS=65536
elif [ "$TOTAL_MEM_MB" -le 8192 ]; then           # 4-8GB   (~250-400+ users)
    RMEM_MAX=33554432; WMEM_MAX=33554432
    SOMAXCONN=65535;   BACKLOG=65535; TW_BUCKETS=65536
    FILE_MAX=2097152;  MIN_FREE_KB=65536; ORPHANS=131072
else                                              # > 8GB   (400+ heavy)
    RMEM_MAX=67108864; WMEM_MAX=67108864
    SOMAXCONN=65535;   BACKLOG=65535; TW_BUCKETS=65536
    FILE_MAX=4194304;  MIN_FREE_KB=98304; ORPHANS=262144
fi

# fs.nr_open must be >= hard nofile (524288); keep it safely above.
NR_OPEN=$FILE_MAX
[ "$NR_OPEN" -lt 1048576 ] && NR_OPEN=1048576

# --- Qdisc: prefer fq for BBR pacing (modprobe returns 0 for built-in too) ---
QDISC="fq"
modprobe sch_fq 2>/dev/null || QDISC="fq_codel"

# --- Congestion: bbr if available, else cubic ---
modprobe tcp_bbr 2>/dev/null || true
CONGESTION="bbr"
grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || CONGESTION="cubic"

echo "[*] Hardware: ${TOTAL_MEM_MB}MB RAM | ${CPU_CORES} cores | NIC: ${DEFAULT_IFACE:-none}"
echo "[*] Profile:  cc=${CONGESTION} qdisc=${QDISC} maxbuf=$((RMEM_MAX/1048576))MB backlog=${BACKLOG}"

# --- Write sysctl config ---
cat <<EOT > "$SYSCTL_FILE"
# ==============================================================================
# Xray / V2Ray High-Concurrency Kernel Profile (TCP + UDP/QUIC)
# Generated on: $(date)
# ==============================================================================

# 1. Congestion control & pacing
net.core.default_qdisc = $QDISC
net.ipv4.tcp_congestion_control = $CONGESTION

# 2. File descriptors
fs.file-max = $FILE_MAX
fs.nr_open = $NR_OPEN
fs.inotify.max_user_watches = 262144
fs.inotify.max_user_instances = 1024

# 3. Listen & device queues
net.core.somaxconn = $SOMAXCONN
net.core.netdev_max_backlog = $BACKLOG
net.ipv4.tcp_max_syn_backlog = $BACKLOG
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000

# 4. Socket buffers (tcp_mem/udp_mem left to kernel autotune on purpose)
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.rmem_max = $RMEM_MAX
net.core.wmem_max = $WMEM_MAX
net.core.optmem_max = 262144
net.ipv4.tcp_rmem = 4096 87380 $RMEM_MAX
net.ipv4.tcp_wmem = 4096 65536 $WMEM_MAX
net.ipv4.tcp_moderate_rcvbuf = 1
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384

# 5. Connection lifecycle (fast recycling for outbound CDN connections)
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_fin_timeout = 10
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_max_tw_buckets = $TW_BUCKETS
net.ipv4.tcp_max_orphans = $ORPHANS
net.ipv4.tcp_rfc1337 = 1

# 6. Keepalive / idle (avoid slow-start stalls between bursts)
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 3
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_notsent_lowat = 131072

# 7. High-latency / mobile ISP resilience
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_ecn = 0
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_syn_retries = 3
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_syncookies = 1

# 8. Memory & swap
vm.swappiness = 10
vm.vfs_cache_pressure = 50
vm.dirty_ratio = 15
vm.dirty_background_ratio = 5
vm.min_free_kbytes = $MIN_FREE_KB
vm.overcommit_memory = 0
vm.max_map_count = 524288

# 9. Security & stability
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
kernel.panic = 10
kernel.pid_max = 4194304
EOT

# 10. Conntrack tuning ONLY if nf_conntrack is already loaded (Docker/UFW/iptables)
if [ -d "/proc/sys/net/netfilter" ]; then
    CONNTRACK_MAX=$((TOTAL_MEM_MB * 64))
    [ "$CONNTRACK_MAX" -lt 131072 ] && CONNTRACK_MAX=131072
    echo "[*] nf_conntrack active -> tuning table for UDP/QUIC..."
    cat <<EOT >> "$SYSCTL_FILE"

# 10. Conntrack (active only because a firewall/Docker loaded it)
net.netfilter.nf_conntrack_max = $CONNTRACK_MAX
net.netfilter.nf_conntrack_tcp_timeout_established = 7200
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_close_wait = 15
net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 30
net.netfilter.nf_conntrack_udp_timeout = 15
net.netfilter.nf_conntrack_udp_timeout_stream = 60
EOT
    if [ -w "/sys/module/nf_conntrack/parameters/hashsize" ]; then
        echo $((CONNTRACK_MAX / 4)) > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true
    fi
else
    echo "[OK] nf_conntrack not active (saves CPU overhead)."
fi

# 11. Neutralize conflicting keys in /etc/sysctl.conf
if [ -f /etc/sysctl.conf ]; then
    cp /etc/sysctl.conf /etc/sysctl.conf.bak-xray 2>/dev/null || true
    for KEY in $(grep -E '^[a-zA-Z0-9_.]+\s*=' "$SYSCTL_FILE" | awk -F= '{gsub(/ /,"",$1); print $1}'); do
        ESC=$(echo "$KEY" | sed 's/\./\\./g')
        sed -i -E "s/^(\s*${ESC}\s*=)/# [xray-autotune] \1/g" /etc/sysctl.conf
    done
fi

# Apply
sysctl --system >/dev/null 2>&1 || sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || true

# 12. NIC / qdisc / RPS-RFS-XPS across all cores
cpu_mask() {  # hex mask supporting up to 64 cores
    local c=$1
    if   [ "$c" -ge 64 ]; then echo "ffffffff,ffffffff"
    elif [ "$c" -gt 32 ]; then printf '%x,ffffffff' $(( (1 << (c - 32)) - 1 ))
    else printf '%x' $(( (1 << c) - 1 )); fi
}

if [ -n "$DEFAULT_IFACE" ] && [ -d "/sys/class/net/$DEFAULT_IFACE" ]; then
    echo "[*] Tuning NIC ($DEFAULT_IFACE) & CPU steering..."
    ip link set dev "$DEFAULT_IFACE" txqueuelen 10000 2>/dev/null || true
    command -v tc >/dev/null 2>&1 && tc qdisc replace dev "$DEFAULT_IFACE" root "$QDISC" 2>/dev/null || true

    if command -v ethtool >/dev/null 2>&1; then
        ethtool -K "$DEFAULT_IFACE" tso on gso on gro on sg on rx on tx on 2>/dev/null || true
        MAX_RX=$(ethtool -g "$DEFAULT_IFACE" 2>/dev/null | awk '/Pre-set maximums:/,/^$/' | awk '/RX:/{print $2; exit}')
        CUR_RX=$(ethtool -g "$DEFAULT_IFACE" 2>/dev/null | awk '/Current hardware settings:/,/^$/' | awk '/RX:/{print $2; exit}')
        if [[ "$MAX_RX" =~ ^[0-9]+$ ]] && [ "$MAX_RX" -gt 0 ]; then
            TARGET_RX=$MAX_RX; [ "$TARGET_RX" -gt 4096 ] && TARGET_RX=4096
            [ "${CUR_RX:-0}" -lt "$TARGET_RX" ] && ethtool -G "$DEFAULT_IFACE" rx "$TARGET_RX" 2>/dev/null || true
        fi
    fi

    if [ -d "/sys/class/net/$DEFAULT_IFACE/queues" ]; then
        MASK=$(cpu_mask "$CPU_CORES")
        RX_COUNT=$(ls -1d /sys/class/net/"$DEFAULT_IFACE"/queues/rx-* 2>/dev/null | wc -l)
        if [ "$RX_COUNT" -gt 0 ]; then
            RFS_ENTRIES=32768
            FLOW_CNT=$((RFS_ENTRIES / RX_COUNT))
            sysctl -w net.core.rps_sock_flow_entries=$RFS_ENTRIES >/dev/null 2>&1 || true
            for rx in /sys/class/net/"$DEFAULT_IFACE"/queues/rx-*; do
                [ -w "$rx/rps_cpus" ]     && echo "$MASK"     > "$rx/rps_cpus"     2>/dev/null || true
                [ -w "$rx/rps_flow_cnt" ] && echo "$FLOW_CNT" > "$rx/rps_flow_cnt" 2>/dev/null || true
            done
            echo "[OK] RPS/RFS on $CPU_CORES cores (mask 0x$MASK, queues $RX_COUNT)."
        fi
        for tx in /sys/class/net/"$DEFAULT_IFACE"/queues/tx-*; do
            [ -w "$tx/xps_cpus" ] && echo "$(cpu_mask "$CPU_CORES")" > "$tx/xps_cpus" 2>/dev/null || true
        done
    fi
fi
echo "[OK] Xray optimization completed at $(date)."
EOF
chmod +x "$INSTALL_PATH"

# ---- 8. Register boot service (systemd) or fallback -------------------------
if [ "$HAS_SYSTEMD" -eq 1 ]; then
    echo -e "\e[1;34m[*] Registering systemd service (boot-once)...\e[0m"
    cat << EOF > "$SERVICE_PATH"
[Unit]
Description=Xray/V2Ray High-Concurrency Kernel & NIC Optimizer
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable xray-autotune.service >/dev/null 2>&1 || true
    systemctl restart xray-autotune.service || "$INSTALL_PATH"
else
    echo -e "\e[1;33m[!] systemd not found. Running tuner now and adding boot hook...\e[0m"
    "$INSTALL_PATH" || true
    # OpenRC / generic fallback via /etc/local.d or rc.local
    if [ -d /etc/local.d ]; then
        cat << EOF > /etc/local.d/xray-autotune.start
#!/bin/sh
$INSTALL_PATH
EOF
        chmod +x /etc/local.d/xray-autotune.start
        command -v rc-update >/dev/null 2>&1 && rc-update add local default 2>/dev/null || true
    elif [ -f /etc/rc.local ]; then
        grep -q "$INSTALL_PATH" /etc/rc.local || sed -i "\#^exit 0#i $INSTALL_PATH" /etc/rc.local
    fi
fi

# ---- 9. Verification report -------------------------------------------------
echo ""
echo -e "\e[1;32m==================================================================\e[0m"
echo -e "\e[1;32m        XRAY / V2RAY OPTIMIZATION VERIFICATION REPORT             \e[0m"
echo -e "\e[1;32m==================================================================\e[0m"
MAIN_IFACE=$(ip -o route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
RPS_VAL=$(cat /sys/class/net/${MAIN_IFACE}/queues/rx-0/rps_cpus 2>/dev/null || echo "N/A")
CONNTRACK_STATUS=$( [ -d /proc/sys/net/netfilter ] && echo "Active ($(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null))" || echo "Disabled (zero overhead)" )

row(){ printf "%-34s : \e[1;36m%s\e[0m\n" "$1" "$2"; }
row "1. Congestion control"        "$(sysctl -n net.ipv4.tcp_congestion_control)"
row "2. Default qdisc"             "$(sysctl -n net.core.default_qdisc)"
row "3. somaxconn"                 "$(sysctl -n net.core.somaxconn)"
row "4. netdev_max_backlog"        "$(sysctl -n net.core.netdev_max_backlog)"
row "5. tcp_max_tw_buckets"        "$(sysctl -n net.ipv4.tcp_max_tw_buckets)"
row "6. udp_rmem_min (QUIC)"       "$(sysctl -n net.ipv4.udp_rmem_min) bytes"
row "7. tcp_slow_start_after_idle" "$(sysctl -n net.ipv4.tcp_slow_start_after_idle) (0=off)"
row "8. fs.file-max"               "$(sysctl -n fs.file-max)"
row "9. fs.nr_open"                "$(sysctl -n fs.nr_open)"
row "10. pid_max"                  "$(sysctl -n kernel.pid_max)"
row "11. RPS mask (rx-0)"          "0x${RPS_VAL} (iface ${MAIN_IFACE:-none})"
row "12. Conntrack"                "${CONNTRACK_STATUS}"
if [ "$HAS_SYSTEMD" -eq 1 ]; then
    row "13. Boot service"         "$(systemctl is-enabled xray-autotune.service 2>/dev/null)"
else
    row "13. Boot service"         "non-systemd (rc.local/local.d hook)"
fi
echo -e "\e[1;32m==================================================================\e[0m"
echo -e "\e[1;33m[NOTE] Reconnect SSH once to see 'ulimit -n' = 524288.\e[0m"

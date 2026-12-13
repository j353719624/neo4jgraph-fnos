#!/usr/bin/env bash
# Neo4j 应用公共函数库：路径、日志、配置生成、进程与端口识别、安装前数据快照。
#
# 由 cmd/main、install_callback、config_callback、upgrade_callback source。
# install_init / uninstall_init / upgrade_init 执行时 target 目录可能已不存在，
# 不能依赖本文件：那三个脚本各自内嵌了“识别并结束本应用服务进程”的同一特征表达式
# 和同一套快照目录布局，修改 PROC_RE / snapshot_dir 时必须同步修改它们。

set -euo pipefail

APP_NAME="${TRIM_APPNAME:-neo4jgraph}"
APP_BASE="/var/apps/${APP_NAME}"
APPDEST="${TRIM_APPDEST:-${APP_BASE}/target}"
PKGVAR="${TRIM_PKGVAR:-/vol2/@appdata/${APP_NAME}}"
PKGETC="${TRIM_PKGETC:-/vol2/@appconf/${APP_NAME}}"

NEO4J_HOME="${APPDEST}/neo4j"
JAVA_HOME="${NEO4J_HOME}/jre"
NEO4J_SCRIPT="${NEO4J_HOME}/bin/neo4j"
NEO4J_ADMIN="${NEO4J_HOME}/bin/neo4j-admin"
CYPHER_SHELL="${NEO4J_HOME}/bin/cypher-shell"
CONF="${NEO4J_HOME}/conf/neo4j.conf"
PID_FILE="${PKGVAR}/run/neo4j.pid"
LOG_DIR="${PKGVAR}/logs"
LOG_FILE="${LOG_DIR}/app.log"           # 应用生命周期日志（安装、启停、设置变更）
LAUNCHER_LOG="${LOG_DIR}/launcher.log"  # neo4j 启停脚本的输出
ERR_LOG="${LOG_DIR}/install.log"        # 安装/设置阶段 cypher-shell 的输出
# 已保存的设置（端口、内存、密码）：设置页留空、覆盖升级未带向导参数时沿用
ENV_FILE="${PKGETC}/neo4j.env"

# 服务进程特征：命令行里同时出现本应用自带的 java 与服务主类。
# cypher-shell / neo4j status 也会拉起同一个 java，但命令行里没有 org.neo4j.server. 主类。
PROC_RE="/${APP_NAME}/neo4j/jre/bin/java .*org\.neo4j\.server\."

umask 027

# 以 root 手工执行时降权到应用用户，行为与飞牛调用（run-as=package）完全一致：
# 否则数据与配置会被写成 root 属主，应用用户之后反而无法启动。
if [[ "$(id -u)" == "0" ]]; then
    _run_user="${TRIM_USERNAME:-$(stat -c '%U' "$PKGVAR" 2>/dev/null || true)}"
    _run_user="${_run_user:-fnneo4j}"
    if [[ "$_run_user" != "root" ]] && id "$_run_user" >/dev/null 2>&1; then
        # HOME 指向该用户自己的目录（不存在则用应用数据卷），不沿用 root 的
        _run_home="$(getent passwd "$_run_user" 2>/dev/null | cut -d: -f6 || true)"
        if [[ -z "$_run_home" || ! -d "$_run_home" ]]; then
            _run_home="$PKGVAR"
        fi
        exec runuser -u "$_run_user" -- env HOME="$_run_home" bash "${BASH_SOURCE[1]}" "$@"
    fi
fi

is_uint() {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

log_msg() {
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    printf '%s - %s\n' "$(date '+%F %T')" "$1" >> "$LOG_FILE" 2>/dev/null || true
}

# 失败信息写入飞牛指定的临时文件（安装/设置失败弹窗显示其内容），记录日志并退出。
fail() {
    log_msg "ERROR: $1"
    printf '%s\n' "$1" > "${TRIM_TEMP_LOGFILE:-/dev/null}" 2>/dev/null || true
    printf '%s\n' "$1" >&2
    exit 1
}

# ---- 已保存的设置 ----

# 读取一项已保存的设置（原样返回，不做任何 shell 解释，密码含特殊字符也安全）。
# 文件不存在时返回空串且退出码为 0：本库处于 set -e -o pipefail 之下，
# 命令替换若把 sed 的非零退出码带出来，调用方会无任何提示地直接退出。
env_get() {
    local value=""
    if [[ -f "$ENV_FILE" ]]; then
        value="$({ sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null || true; } | head -n 1)"
    fi
    printf '%s' "$value"
}

load_env() {
    NEO4J_BOLT_PORT="$(env_get NEO4J_BOLT_PORT)"
    NEO4J_HEAP_MB="$(env_get NEO4J_HEAP_MB)"
    NEO4J_PAGECACHE_MB="$(env_get NEO4J_PAGECACHE_MB)"
    NEO4J_PASSWORD="$(env_get NEO4J_PASSWORD)"
}

# 保存设置。参数：$1 端口 $2 堆 MB $3 页缓存 MB $4 密码（空=保留已保存的密码）
save_env() {
    local pass="${4:-}"
    [[ -n "$pass" ]] || pass="$(env_get NEO4J_PASSWORD)"
    mkdir -p "$PKGETC" 2>/dev/null || true
    (
        umask 077
        printf 'NEO4J_BOLT_PORT=%s\nNEO4J_HEAP_MB=%s\nNEO4J_PAGECACHE_MB=%s\nNEO4J_PASSWORD=%s\n' \
            "$1" "$2" "$3" "$pass" > "$ENV_FILE"
    )
}

# ---- 进程 ----

# 本应用 Neo4j 服务进程的 pid（每行一个）
server_pids() {
    pgrep -f "$PROC_RE" 2>/dev/null || true
}

is_running() {
    [[ -n "$(server_pids)" ]]
}

# 结束本应用全部服务进程并确认退出。参数：$1 强杀前等待秒数
# SIGTERM 就是 neo4j stop 使用的信号，服务会先完成 checkpoint 再退出。
kill_server() {
    local timeout="${1:-60}" i=0
    [[ -n "$(server_pids)" ]] || return 0
    server_pids | xargs -r kill 2>/dev/null || true
    while (( i < timeout )) && is_running; do
        sleep 1
        i=$((i + 1))
    done
    if is_running; then
        log_msg "Neo4j 未在 ${timeout} 秒内退出，强制结束"
        pkill -9 -f "$PROC_RE" 2>/dev/null || true
        i=0
        while (( i < 10 )) && is_running; do
            sleep 1
            i=$((i + 1))
        done
    fi
    rm -f "$PID_FILE" 2>/dev/null || true
    ! is_running
}

# ---- 端口 ----

bolt_port() {
    printf '%s' "${NEO4J_BOLT_PORT:-7687}"
}

port_in_use() {
    [[ -n "$(ss -Hltn 2>/dev/null | awk -v p=":$(bolt_port)" '$4 ~ p"$"' || true)" ]]
}

# 等待 bolt 端口被“本应用的服务进程”监听。参数：$1 超时秒数
# 只认自己的进程：端口被别的程序占着时不算就绪，否则会拿别的服务当 Neo4j 去验证。
wait_ready() {
    local timeout="${1:-180}" i=0 mine line pid
    while (( i < timeout )); do
        mine=" $(server_pids | tr '\n' ' ') "
        if [[ "$mine" != " " ]]; then
            while IFS= read -r line; do
                [[ -z "$line" ]] && continue
                for pid in $(printf '%s' "$line" | grep -o 'pid=[0-9]*' | cut -d= -f2 || true); do
                    if [[ "$mine" == *" $pid "* ]]; then
                        return 0
                    fi
                done
            done < <(ss -Hltnp 2>/dev/null | awk -v p=":$(bolt_port)" '$4 ~ p"$"')
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# ---- 配置 ----

# 生成托管配置：PKGETC 留档一份，conf/ 下放生效的一份。
# 参数：$1 bolt 端口 $2 堆 MB $3 页缓存 MB $4 是否开启账号认证（默认 true）
write_conf() {
    local port="$1" heap="$2" cache="$3" auth="${4:-true}"
    mkdir -p "${NEO4J_HOME}/conf" "$PKGETC" "$PKGVAR/data" "$LOG_DIR" "$PKGVAR/run" "$PKGVAR/import"
    cat > "${PKGETC}/neo4j.conf" <<EOF
# 本文件由飞牛 fnOS 应用 ${APP_NAME} 自动生成，配置变更时会被整份重写。
server.directories.data=${PKGVAR}/data
server.directories.logs=${PKGVAR}/logs
server.directories.run=${PKGVAR}/run
server.directories.import=${PKGVAR}/import
server.directories.plugins=${NEO4J_HOME}/plugins
# 仅监听本机；HTTP 管理口关闭（7474 常被其他服务占用，WeKnora 只走 bolt）
server.default_listen_address=127.0.0.1
server.bolt.listen_address=127.0.0.1:${port}
server.http.enabled=false
server.memory.heap.max_size=${heap}m
server.memory.pagecache.size=${cache}m
dbms.security.auth_enabled=${auth}
server.jvm.additional=-XX:+UseG1GC
server.jvm.additional=-Djdk.tls.ephemeralDHKeySize=2048
EOF
    cp -f "${PKGETC}/neo4j.conf" "$CONF"
}

# 执行一条 Cypher，输出追加到 ERR_LOG，返回其退出码。
# 参数：$1 密码（空=不带密码） $2 语句
cypher() {
    local pass="$1" stmt="$2"
    local args=(-a "bolt://127.0.0.1:$(bolt_port)" -u neo4j)
    [[ -n "$pass" ]] && args+=(-p "$pass")
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    env JAVA_HOME="$JAVA_HOME" NEO4J_HOME="$NEO4J_HOME" \
        "$CYPHER_SHELL" "${args[@]}" "$stmt" >> "$ERR_LOG" 2>&1 </dev/null
}

# ---- 安装前数据快照 ----
# 飞牛在任何一次安装失败（包括 install_init 的参数校验失败）后都会回滚并清空应用数据卷，
# 卸载时选择保留的数据也一起被清掉；共享目录不受影响。因此 install_init / upgrade_init
# 在动任何东西之前，先把数据目录 reflink 克隆到共享目录；数据卷被清空后，
# install_callback 发现数据目录为空，就从这里认领回来。

snapshot_dir() {
    local root
    root="$(dirname "$(dirname "$PKGVAR")")"   # /vol2/@appdata/<app> -> /vol2
    printf '%s/@appshare/%s/backup/pre-install\n' "$root" "$APP_NAME"
}

data_initialized() {
    [[ -n "$(ls -A "${PKGVAR}/data/databases" 2>/dev/null || true)" ]]
}

# 把安装前快照认领回数据目录。只在数据目录未初始化时生效，没有快照返回 1。
adopt_snapshot() {
    local snap
    data_initialized && return 1
    snap="$(snapshot_dir)"
    [[ -d "${snap}/data" ]] || return 1
    mkdir -p "$PKGVAR"
    if ! cp -a --reflink=auto "${snap}/data" "${PKGVAR}/data.pre-install"; then
        rm -rf "${PKGVAR}/data.pre-install"
        return 1
    fi
    rm -rf "${PKGVAR}/data"
    mv "${PKGVAR}/data.pre-install" "${PKGVAR}/data"
    mkdir -p "$PKGETC"
    if [[ -f "${snap}/neo4j.env" ]]; then
        cp -a "${snap}/neo4j.env" "$ENV_FILE" 2>/dev/null || true
    fi
    log_msg "数据卷为空，已从安装前快照恢复数据：${snap}"
}

# 安装成功后快照即完成使命，删除；避免日后用户选择清空数据时被旧快照“复活”。
drop_snapshot() {
    rm -rf "$(snapshot_dir)" 2>/dev/null || true
}

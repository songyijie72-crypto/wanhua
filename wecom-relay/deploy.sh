#!/usr/bin/env bash
# 企业微信中转服务部署脚本
#
# 状态：Raiden 已于 2026-12-17 14:50 批准部署，交给守真在服务器上执行。
# 不要动现有站点 /ielts 和 /mimu，不要把智能体功能导览放上服务器。
#
# 用途：在 songyijie.cn 的 ECS 上以 root 运行，完成：
#   1. 安装 relay.py 到 /opt/wecom-relay/ 并注册为 systemd 服务（wecom-relay）
#   2. 生成 /etc/nginx/snippets/wecom-relay.conf，并在 songyijie.cn 的 443
#      server 块内插入 include，反代 /wecom/ 以及 /api/inbox、/api/send
#   3. 校验 nginx 配置、重载 nginx、检查服务健康
#
# 用法（在 Raiden 电脑上由守真执行，先把 deploy.sh 和同目录 relay.py 传上去）：
#   scp -P 2222 deploy.sh relay.py root@8.153.157.249:/tmp/wecom-relay/
#   ssh -p 2222 root@8.153.157.249 'bash /tmp/wecom-relay/deploy.sh'
#
# 首次运行如果 /opt/wecom-relay/.env 不存在，会生成模板（权限 600）并退出；
# 按模板填好企业微信参数和 RELAY_API_TOKEN 后，重新执行本脚本即可。
# 脚本可重复执行：已有 .env 不会被覆盖，nginx include 已存在时不会重复插入。
set -euo pipefail
umask 022

APP_DIR=/opt/wecom-relay
SERVICE=wecom-relay
SERVICE_USER=wecom-relay
SERVICE_GROUP=wecom-relay
ENV_FILE="$APP_DIR/.env"
UNIT_FILE="/etc/systemd/system/${SERVICE}.service"
NGINX_SNIPPET=/etc/nginx/snippets/wecom-relay.conf
NGINX_INCLUDE="include ${NGINX_SNIPPET};"
BACKUP_DIR=/var/backups/wecom-relay

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELAY_SRC="${RELAY_PY:-$SCRIPT_DIR/relay.py}"

log()  { printf '[deploy] %s\n' "$*"; }
die()  { printf '[deploy] 错误：%s\n' "$*" >&2; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
    die "请以 root 身份在服务器上运行本脚本"
fi

for cmd in python3 openssl systemctl nginx; do
    command -v "$cmd" >/dev/null 2>&1 || die "缺少命令：$cmd"
done

[ -f "$RELAY_SRC" ] || die "找不到 relay.py：$RELAY_SRC（请把 relay.py 与 deploy.sh 放在同一目录，或通过 RELAY_PY 指定路径）"

# ---------- 1. 运行用户与目录 ----------
if ! getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
    log "创建系统用户组 $SERVICE_GROUP"
    groupadd --system "$SERVICE_GROUP"
fi
if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
    log "创建系统用户 $SERVICE_USER"
    useradd --system --no-create-home --home-dir "$APP_DIR" \
        --gid "$SERVICE_GROUP" --shell /usr/sbin/nologin "$SERVICE_USER"
fi

install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0750 "$APP_DIR"
install -o root -g "$SERVICE_GROUP" -m 0750 "$RELAY_SRC" "$APP_DIR/relay.py"
if [ -e "$APP_DIR/inbox.jsonl" ]; then
    chown "$SERVICE_USER:$SERVICE_GROUP" "$APP_DIR/inbox.jsonl"
    chmod 0640 "$APP_DIR/inbox.jsonl"
fi
log "已安装 $APP_DIR/relay.py"

# ---------- 2. 环境变量文件（只生成模板，不代填密钥） ----------
if [ ! -f "$ENV_FILE" ]; then
    cat > "$ENV_FILE" <<'EOF'
# 企业微信中转服务环境变量（systemd EnvironmentFile 格式，不要加 export）
# 填写完成后重新运行 deploy.sh。
WECOM_CORP_ID=CHANGE_ME
WECOM_SECRET=CHANGE_ME
WECOM_AGENT_ID=CHANGE_ME
WECOM_TOKEN=CHANGE_ME
WECOM_ENCODING_AES_KEY=CHANGE_ME
RELAY_API_TOKEN=CHANGE_ME
RELAY_PORT=8765
RELAY_INBOX=/opt/wecom-relay/inbox.jsonl
EOF
    chown root:root "$ENV_FILE"
    chmod 0600 "$ENV_FILE"
    log "已生成环境变量模板：$ENV_FILE（权限 600）"
    log "请填写 WECOM_CORP_ID / WECOM_SECRET / WECOM_AGENT_ID / WECOM_TOKEN /"
    log "WECOM_ENCODING_AES_KEY / RELAY_API_TOKEN，然后重新运行本脚本。"
    exit 2
fi

chown root:root "$ENV_FILE"
chmod 0600 "$ENV_FILE"

env_get() {
    # 取最后一次出现的 KEY=VALUE，去掉行尾空白
    grep -E "^[[:space:]]*${1}=" "$ENV_FILE" | tail -n 1 | cut -d= -f2- | sed 's/[[:space:]]*$//'
}

missing=""
for key in WECOM_CORP_ID WECOM_SECRET WECOM_AGENT_ID WECOM_TOKEN \
           WECOM_ENCODING_AES_KEY RELAY_API_TOKEN; do
    val="$(env_get "$key" || true)"
    if [ -z "$val" ] || [ "$val" = "CHANGE_ME" ]; then
        missing="$missing $key"
    fi
done
[ -z "$missing" ] || die "请先在 $ENV_FILE 填写：$missing"

AGENT_ID_VAL="$(env_get WECOM_AGENT_ID)"
case "$AGENT_ID_VAL" in
    ''|*[!0-9]*) die "WECOM_AGENT_ID 必须是数字：$AGENT_ID_VAL" ;;
esac

PORT="$(env_get RELAY_PORT || true)"
[ -n "$PORT" ] || PORT=8765
case "$PORT" in
    ''|*[!0-9]*) die "RELAY_PORT 必须是数字：$PORT" ;;
esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "RELAY_PORT 超出范围：$PORT"

# ---------- 3. systemd 服务 ----------
log "写入 systemd 单元：$UNIT_FILE"
cat > "$UNIT_FILE" <<EOF
[Unit]
Description=WeCom <-> Muse relay service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_GROUP}
WorkingDirectory=${APP_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=/usr/bin/python3 ${APP_DIR}/relay.py
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectControlGroups=true
ProtectKernelModules=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=true
ReadWritePaths=${APP_DIR}

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "$UNIT_FILE"

log "启动/重启 $SERVICE"
systemctl daemon-reload
systemctl enable "$SERVICE" >/dev/null
systemctl restart "$SERVICE"

healthy=0
for _ in $(seq 1 20); do
    if python3 - "$PORT" >/dev/null 2>&1 <<'PY'
import sys, urllib.request
urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/healthz", timeout=1).read()
PY
    then
        healthy=1
        break
    fi
    sleep 0.5
done
if [ "$healthy" -ne 1 ]; then
    systemctl status --no-pager "$SERVICE" || true
    journalctl -u "$SERVICE" -n 30 --no-pager || true
    die "服务未通过健康检查（127.0.0.1:${PORT}/healthz）"
fi
log "服务健康检查通过（127.0.0.1:${PORT}/healthz）"

# ---------- 4. nginx 反代 ----------
install -d -m 0755 "$(dirname "$NGINX_SNIPPET")"
cat > "$NGINX_SNIPPET" <<EOF
# 由 deploy.sh 生成：企业微信中转服务反代
# 仅占用 /wecom/、/api/inbox、/api/send，不动 /ielts、/mimu 及其他路径。
location ^~ /wecom/ {
    proxy_pass http://127.0.0.1:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_read_timeout 30s;
}

location = /api/inbox {
    proxy_pass http://127.0.0.1:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_read_timeout 30s;
}

location = /api/send {
    proxy_pass http://127.0.0.1:${PORT};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_read_timeout 30s;
}
EOF
chmod 0644 "$NGINX_SNIPPET"

install -d -m 0755 "$BACKUP_DIR"

log "检查 songyijie.cn 的 nginx server 块并挂载反代片段"
MODIFIED="$(python3 - "$NGINX_SNIPPET" "$NGINX_INCLUDE" "$BACKUP_DIR" <<'PY'
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

snippet_path, include_directive, backup_dir = sys.argv[1:4]


def fail(msg):
    sys.stderr.write("[deploy] 错误：" + msg + "\n")
    sys.exit(1)


def nginx_test():
    return subprocess.run(["nginx", "-t"], capture_output=True, text=True)


def scan_server_blocks(text):
    """返回 text 中所有 server { ... } 块的花括号位置。"""
    blocks = []
    stack = []
    i = 0
    n = len(text)
    last_token = ""
    while i < n:
        c = text[i]
        if c == "#":
            j = text.find("\n", i)
            i = n if j == -1 else j + 1
            continue
        if c in ("'", '"'):
            quote = c
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                    continue
                if text[i] == quote:
                    i += 1
                    break
                i += 1
            last_token = "STRING"
            continue
        if c.isalnum() or c == "_":
            j = i
            while j < n and (text[j].isalnum() or text[j] in "_-."):
                j += 1
            last_token = text[i:j]
            i = j
            continue
        if c == "{":
            stack.append((last_token == "server", i))
            last_token = ""
            i += 1
            continue
        if c == "}":
            if stack:
                is_server, start = stack.pop()
                if is_server:
                    blocks.append((start, i))
            last_token = ""
            i += 1
            continue
        if c == ";":
            last_token = ";"
            i += 1
            continue
        if c.isspace():
            i += 1
            continue
        last_token = c
        i += 1
    return blocks


def listens_on_443(block):
    for m in re.finditer(r"(?m)^\s*listen\s+([^;]+);", block):
        toks = m.group(1).split()
        if not toks:
            continue
        first = toks[0]
        if first == "443" or first.endswith(":443"):
            return True
    return False


def tls_config_files():
    p = subprocess.run(["nginx", "-T"], capture_output=True, text=True)
    if p.returncode != 0:
        fail("nginx -T 失败：\n" + (p.stderr or p.stdout))
    files = []
    for line in (p.stdout + "\n" + p.stderr).splitlines():
        m = re.match(r"# configuration file (.+):\s*$", line.strip())
        if not m:
            continue
        path = m.group(1).strip()
        if os.path.realpath(path) == os.path.realpath(snippet_path):
            continue
        if path not in files:
            files.append(path)
    return files


candidates = []
for path in tls_config_files():
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except (OSError, UnicodeDecodeError):
        continue
    for start, end in scan_server_blocks(text):
        block = text[start:end + 1]
        m = re.search(r"(?m)^\s*server_name\s+([^;]+);", block)
        if not m:
            continue
        names = m.group(1).split()
        if not any(n in ("songyijie.cn", "*.songyijie.cn", ".songyijie.cn") for n in names):
            continue
        if not listens_on_443(block):
            continue
        candidates.append((path, text, start, end))

if not candidates:
    fail("未找到 songyijie.cn 的 443 server 块，请手动在对应 server 块内加入：\n    " + include_directive)

if len(candidates) > 1:
    names = ", ".join(c[0] for c in candidates)
    fail("找到多个 songyijie.cn 的 443 server 块（" + names + "），为避免改错已中止，请手动加入：\n    " + include_directive)

path, text, start, end = candidates[0]
block = text[start:end + 1]
if re.search(r"(?m)^\s*include\s+[^;]*wecom-relay\.conf\s*;", block):
    print("already")
    t = nginx_test()
    if t.returncode != 0:
        fail("现有 nginx 配置未通过 nginx -t：\n" + (t.stderr or t.stdout))
    sys.exit(0)

real_path = os.path.realpath(path)
backup_name = os.path.basename(real_path) + "." + time.strftime("%Y%m%d-%H%M%S") + ".bak"
backup_path = os.path.join(backup_dir, backup_name)
shutil.copy2(real_path, backup_path)

new_text = text[:end] + "\n    " + include_directive + "\n" + text[end:]
tmp_fd, tmp_path = tempfile.mkstemp(prefix=".wecom-relay-", dir=os.path.dirname(real_path))
try:
    with os.fdopen(tmp_fd, "w", encoding="utf-8") as f:
        f.write(new_text)
    shutil.copystat(real_path, tmp_path)
    os.replace(tmp_path, real_path)
except Exception:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
    raise

t = nginx_test()
if t.returncode != 0:
    shutil.copy2(backup_path, real_path)
    fail("修改 nginx 配置后 nginx -t 失败，已回滚到备份 " + backup_path + "：\n" + (t.stderr or t.stdout))

print(real_path)
PY
)"

case "$MODIFIED" in
    already)
        log "nginx 已包含反代片段 include，跳过修改"
        ;;
    /*)
        log "已在 $MODIFIED 的 songyijie.cn 443 server 块中插入 include（备份目录：$BACKUP_DIR）"
        ;;
    *)
        die "配置处理返回异常：$MODIFIED"
        ;;
esac

log "重载 nginx"
systemctl reload nginx

# ---------- 5. 部署结果 ----------
log "部署完成"
log "  systemd 服务：$SERVICE（已 enabled，重启策略 always）"
log "  环境变量文件：$ENV_FILE（600）"
log "  反代路径：/wecom/callback、/api/inbox、/api/send -> 127.0.0.1:${PORT}"
log "  下一步（企业微信后台）："
log "    - 应用 → 接收消息 → 设置 API 接收，URL 填 https://songyijie.cn/wecom/callback"
log "    - 企业可信 IP 填 ECS 公网 IP 8.153.157.249"
log "    - 验证：GET /api/inbox?since=0（带 Authorization: Bearer <RELAY_API_TOKEN>）"

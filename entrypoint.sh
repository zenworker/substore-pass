#!/bin/sh
set -eu

: "${BACKUP_REMOTE:=}"
: "${BACKUP_INTERVAL_SECONDS:=3600}"
: "${BACKUP_RETENTION:=5}"
: "${SUB_STORE_DATA_BASE_PATH:=/data}"

DATA_DIR="$SUB_STORE_DATA_BASE_PATH"
WORK_DIR="/tmp/sub-store-backup"
MANIFEST_KEY="${BACKUP_REMOTE%/}/manifest.json"

mkdir -p "$DATA_DIR" "$WORK_DIR"

log_error() {
    echo "$*" >&2
}

# 远端可达性单独检查。S3 权限错误、endpoint 写错时不能当成"首次部署"，
# 否则会用空数据目录启动，看起来像数据全部丢失。
require_remote_reachable() {
    if ! rclone lsf "$BACKUP_REMOTE" >/dev/null 2>&1; then
        log_error "对象存储不可访问: $BACKUP_REMOTE"
        rclone lsf "$BACKUP_REMOTE" >&2 || true
        exit 1
    fi
}

restore_latest() {
    require_remote_reachable

    # manifest.json 不存在才视为首次部署
    if ! rclone lsf "$BACKUP_REMOTE" --max-depth 1 | grep -Fqx 'manifest.json'; then
        echo "未找到备份清单，按首次部署启动。"
        return
    fi

    rclone copyto "$MANIFEST_KEY" "$WORK_DIR/manifest.json"
    node -e 'const m=require(process.argv[1]); if(m.version!==1||!Array.isArray(m.snapshots))process.exit(2); for(const s of m.snapshots) console.log(s.key+" "+s.sha256)' \
        "$WORK_DIR/manifest.json" > "$WORK_DIR/candidates.txt"

    if [ ! -s "$WORK_DIR/candidates.txt" ]; then
        echo "备份清单中没有快照，按首次部署启动。"
        return
    fi

    # 按清单顺序（新→旧）逐个校验：可下载、哈希一致、tar 可读。最新一份损坏时
    # 自动回退到上一份，只有全部不可用才拒绝启动。
    while read -r KEY EXPECTED; do
        case "$KEY" in
            snapshots/*.tar.gz) ;;
            *) log_error "忽略非法快照路径: $KEY"; continue ;;
        esac
        if ! rclone copyto "${BACKUP_REMOTE%/}/$KEY" "$WORK_DIR/restore.tar.gz" 2>/dev/null; then
            log_error "快照无法下载，跳过: $KEY"; continue
        fi
        if ! printf '%s  %s\n' "$EXPECTED" "$WORK_DIR/restore.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
            log_error "快照哈希不一致，跳过: $KEY"; continue
        fi
        if ! tar -tzf "$WORK_DIR/restore.tar.gz" >/dev/null 2>&1; then
            log_error "快照解包失败，跳过: $KEY"; continue
        fi
        find "$DATA_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} \;
        tar -xzf "$WORK_DIR/restore.tar.gz" -C "$DATA_DIR"
        echo "已从快照恢复: $KEY"
        return
    done < "$WORK_DIR/candidates.txt"

    log_error "清单中的快照全部不可用，拒绝以空数据目录启动。"
    exit 1
}

backup_once() {
    local STAMP SNAP FILE KEY HASH
    STAMP=$(date -u +%Y%m%dT%H%M%SZ)
    SNAP="$WORK_DIR/$STAMP.tar.gz"
    KEY="snapshots/$STAMP-$$.tar.gz"

    # 状态文件是多个 JSON，应用可能正在写入。打包前先确认全部可解析，
    # 解析失败就放弃本次备份、保留上一份清单，避免把半截文件上传成新备份。
    node - "$DATA_DIR" <<'NODE'
const fs = require('fs');
const path = require('path');
const directory = process.argv[2];
for (const name of fs.readdirSync(directory).filter(name => name.endsWith('.json'))) {
    JSON.parse(fs.readFileSync(path.join(directory, name), 'utf8'));
}
NODE

    tar -czf "$SNAP" -C "$DATA_DIR" .
    HASH=$(sha256sum "$SNAP" | awk '{print $1}')
    rclone copyto "$SNAP" "${BACKUP_REMOTE%/}/$KEY"

    if rclone lsf "$BACKUP_REMOTE" --max-depth 1 | grep -Fqx 'manifest.json'; then
        rclone copyto "$MANIFEST_KEY" "$WORK_DIR/manifest.json"
        node -e 'const m=require(process.argv[1]); if(m.version!==1||!Array.isArray(m.snapshots))process.exit(2)' "$WORK_DIR/manifest.json"
    else
        printf '{"version":1,"snapshots":[]}\n' > "$WORK_DIR/manifest.json"
    fi

    node - "$WORK_DIR/manifest.json" "$KEY" "$HASH" "$BACKUP_RETENTION" <<'NODE'
const fs = require('fs');
const [file, key, sha256, retention] = process.argv.slice(2);
const manifest = JSON.parse(fs.readFileSync(file, 'utf8'));
const snapshots = [{ key, sha256, createdAt: new Date().toISOString() },
    ...manifest.snapshots.filter(item => item.key !== key)];
fs.writeFileSync(file, JSON.stringify({
    version: 1,
    snapshots: snapshots.slice(0, Math.max(1, Number.parseInt(retention, 10) || 5)),
}, null, 2));
NODE

    # 先让清单指向可用快照，再删旧文件；顺序反了会留下指向已删除对象的清单。
    rclone copyto "$WORK_DIR/manifest.json" "$MANIFEST_KEY"

    node -e 'for (const item of require(process.argv[1]).snapshots) console.log(item.key)' \
        "$WORK_DIR/manifest.json" > "$WORK_DIR/retained.txt"
    rclone lsf "${BACKUP_REMOTE%/}/snapshots" --files-only | while read -r FILE; do
        case "$FILE" in
            *.tar.gz)
                if ! grep -Fqx "snapshots/$FILE" "$WORK_DIR/retained.txt"; then
                    rclone deletefile "${BACKUP_REMOTE%/}/snapshots/$FILE"
                fi
                ;;
        esac
    done
    echo "备份完成: $KEY"
}

BACKUP_ENABLED=1
if [ -z "$BACKUP_REMOTE" ]; then
    BACKUP_ENABLED=0
    log_error "BACKUP_REMOTE 未配置，对象存储备份已关闭；数据只保存在 $DATA_DIR。"
    log_error "PaaS 无持久化目录时这样部署会在重启后丢数据。"
else
    restore_latest
fi

BACKUP_PID=""
if [ "$BACKUP_ENABLED" = "1" ]; then
    (
        while :; do
            sleep "$BACKUP_INTERVAL_SECONDS"
            backup_once || log_error "本次备份失败，清单保持上一份可用快照。"
        done
    ) &
    BACKUP_PID=$!
fi

shutdown() {
    trap - TERM INT
    # 先停应用，避免收尾备份继续追赶新写入
    kill -TERM "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
    if [ -n "$BACKUP_PID" ]; then
        kill "$BACKUP_PID" 2>/dev/null || true
        wait "$BACKUP_PID" 2>/dev/null || true
        # 尽力而为：平台可能已进入强杀倒计时
        backup_once || log_error "收尾备份失败。"
    fi
    exit 0
}
trap shutdown TERM INT

"$@" &
APP_PID=$!
wait "$APP_PID"

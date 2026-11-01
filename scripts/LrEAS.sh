#!/bin/sh
# ============================================================
# LrEAS — Lightroom Export Auto Script
#
# 通用 Photoshop 后处理自动化脚本：
#   LR 导出 JPEG 后自动调用 Photoshop 回放预录 Action，
#   执行任意滤镜/插件处理，另存为新文件并清理原文件。
#
# 工作流程：
#   1. LR 导出 JPEG 后调用本脚本：每批导出只调用一次，
#      本批全部文件路径作为多个参数依次传入（$1 $2 $3 ...）
#   2. 脚本遍历全部参数，逐张通过 AppleScript 调 Photoshop 执行 JSX
#   3. JSX 在 PS 中：打开 JPEG → 回放 Action → 另存为 JPEG
#   4. 仅在确认输出文件生成后，才删除原始 JPEG 和临时 PSD
#
# 批量导出串行化：
#   实测（2026-11-02）：LR 对 3 张照片的批量导出只调用本脚本 1 次、
#   传入 3 个路径，而不是每张照片各调一次。若只处理 $1，
#   批量导出时就会出现“只有第一张应用了 Action”的现象。
#   本脚本在锁内逐张处理全部参数；mkdir 原子锁用于防止
#   多个导出批次并发操作 Photoshop。锁内写入持有者 PID；
#   若持有者进程已死亡且锁龄超过 STALE_GRACE 秒，或锁龄
#   超过 STALE_SECONDS，判定为陈旧锁，立即强制清除，
#   不会让整个批次卡死。
#
# 滤镜调用方式：
#   通过 app.doAction(ACTION_NAME, ACTION_SET) 回放预录的 PS Action
#   用户需在 PS 中录制包含目标滤镜步骤的 Action
#
# 录制 Action 步骤：
#   1. PS 中打开任意照片
#   2. 窗口 → 动作，新建 Action Set 和 Action
#   3. 开始录制
#   4. 执行目标滤镜/插件操作（如 Portraiture、Nik Collection、Topaz 等）
#   5. 调整参数，点确定
#   6. 停止录制
# ============================================================

# ==================== CONFIG ====================
# Action 名称和 Action Set 名称（需与 PS 中录制的一致）
ACTION_NAME="Portraiture"
ACTION_SET="AutoPortraiture"

# Photoshop 版本（已测试：2024、2025、2026，其余版本未测试）
PS_VERSION="2025"

# 输出 JPEG 质量 (1-12, 12 = 最高)
JPEG_QUALITY=12

# 锁排队上限（秒）：批量导出时单张等待的最长时间。
# 必须大于"队列中前序照片总处理时长"，宁大勿小。
LOCK_TIMEOUT=3600

# 陈旧锁判定：持有者 PID 已死且锁龄超过此秒数 → 强制清除
STALE_GRACE=15
# 陈旧锁兜底：无论持有者是否存活，锁龄超过此秒数 → 强制清除
STALE_SECONDS=1800

# AppleScript 调用 Photoshop 失败时的重试次数（应对 PS 启动竞态）
PS_RETRIES=3
# ================================================

LOCK_DIR="/tmp/lreas.lock"
LOCK_PID_FILE="$LOCK_DIR/pid"

# --- 日志：三级降级，确保任何启动环境下都能留痕 ---
# LR 启动脚本时 $HOME 可能异常（如未设置），因此最后回退到 TMPDIR/tmp
LOG_PRIMARY="$HOME/Desktop/lreas.log"
LOG_SECOND="$HOME/Library/Logs/lreas.log"
LOG_FALLBACK="${TMPDIR:-/tmp}/lreas.log"

if (echo "=== LrEAS session start ===" >> "$LOG_PRIMARY") 2>/dev/null; then
    LOGFILE="$LOG_PRIMARY"
elif (mkdir -p "$HOME/Library/Logs" 2>/dev/null && echo "fallback" >> "$LOG_SECOND") 2>/dev/null; then
    LOGFILE="$LOG_SECOND"
else
    LOGFILE="$LOG_FALLBACK"
fi

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') | [$$] $1" >> "$LOGFILE" 2>/dev/null
}

notify() {
    osascript -e "display notification \"$1\" with title \"LrEAS\" $2" 2>/dev/null
}

log "=== Export Action called ==="
log "env: HOME=${HOME:-(unset)} PWD=$PWD PPID=$(ps -o comm= -p $PPID 2>/dev/null || echo unknown)"
log "Args: $# file(s)"

if [ $# -eq 0 ]; then
    log "ERROR: No input file provided"
    notify "Error: No input file"
    exit 1
fi

# --- 文件锁：确保批量导出时串行操作 Photoshop ---
# 释放函数：仅当锁仍归属本进程时才删除，避免误删他人锁
lock_release() {
    if [ -f "$LOCK_PID_FILE" ] && [ "$(cat "$LOCK_PID_FILE" 2>/dev/null)" = "$$" ]; then
        rm -rf "$LOCK_DIR" 2>/dev/null
    fi
}
trap 'lock_release' EXIT

# 进程存活检测
pid_alive() {
    kill -0 "$1" 2>/dev/null
}

# 陈旧锁检测：返回 0 表示锁已陈旧可清除
lock_is_stale() {
    [ -d "$LOCK_DIR" ] || return 1
    NOW=$(date +%s)
    LOCK_AGE_TIME=$(stat -f%m "$LOCK_DIR" 2>/dev/null || echo "$NOW")
    AGE=$((NOW - LOCK_AGE_TIME))
    # 兜底：锁龄超上限，无论持有者死活都清除
    if [ $AGE -ge $STALE_SECONDS ]; then
        return 0
    fi
    # PID 已死且已过宽限期 → 崩溃残留，清除
    if [ -f "$LOCK_PID_FILE" ]; then
        HOLDER=$(cat "$LOCK_PID_FILE" 2>/dev/null)
        if [ -n "$HOLDER" ] && ! pid_alive "$HOLDER" && [ $AGE -ge $STALE_GRACE ]; then
            return 0
        fi
    fi
    return 1
}

WAITED=0
while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    # 先检查陈旧锁（不必先等满超时）
    if lock_is_stale; then
        log "WARNING: Stale lock detected (holder dead or age limit), force removing"
        rm -rf "$LOCK_DIR" 2>/dev/null
        continue
    fi
    if [ $WAITED -ge $LOCK_TIMEOUT ]; then
        log "ERROR: Lock queue timeout after ${LOCK_TIMEOUT}s (holder alive?), giving up"
        notify "Error: Batch queue timeout"
        exit 1
    fi
    sleep 1
    WAITED=$((WAITED + 1))
done
echo "$$" > "$LOCK_PID_FILE" 2>/dev/null
log "Lock acquired (waited ${WAITED}s)"

# --- 单张处理：生成 JSX → 调 PS → 校验输出 → 清理原图与临时 PSD ---
process_one() {
BASENAME=$(basename "$INPUT_FILE")
FILENAME="${BASENAME%.*}"
DIRNAME=$(dirname "$INPUT_FILE")
OUTPUT_FILE="$DIRNAME/${FILENAME}_${ACTION_NAME}.jpg"

log "Output: $OUTPUT_FILE"
notify "Processing: $BASENAME..."

if [ ! -f "$INPUT_FILE" ]; then
    log "ERROR: File not found: $INPUT_FILE"
    notify "Error: File not found"
    return 1
fi

JSX_FILE="/tmp/lreas_$$.jsx"
cat > "$JSX_FILE" << JSXEND
(function() {
    var inputFile = "$INPUT_FILE";
    var outputFile = "$OUTPUT_FILE";
    var jpegQuality = $JPEG_QUALITY;
    var actionName = "$ACTION_NAME";
    var actionSet = "$ACTION_SET";

    // 禁用所有 PS 对话框
    app.displayDialogs = DialogModes.NO;

    // --- Step 1: 打开文件 ---
    var file = new File(inputFile);
    if (!file.exists) {
        $.writeln("ERROR: File not found: " + inputFile);
        return;
    }
    var doc = app.open(file);
    if (!doc) {
        $.writeln("ERROR: Failed to open document");
        return;
    }
    $.writeln("Opened: " + inputFile);

    // --- Step 2: 复制背景图层 ---
    try {
        var bgLayer = doc.artLayers.getByName("Background");
        if (bgLayer) bgLayer.duplicate();
    } catch (e) {}

    // --- Step 3: 回放 Action ---
    try {
        app.doAction(actionName, actionSet);
        $.writeln("Action applied: " + actionSet + "/" + actionName);
    } catch (e) {
        $.writeln("Action failed: " + e.toString());
    }

    // --- Step 4: 合并图层 ---
    doc.flatten();

    // --- Step 5: 另存为 JPEG ---
    var outFile = new File(outputFile);
    var jpegOpts = new JPEGSaveOptions();
    jpegOpts.quality = jpegQuality;
    jpegOpts.matte = MatteType.NONE;
    doc.saveAs(outFile, jpegOpts, true, Extension.LOWERCASE);
    $.writeln("Saved: " + outputFile);

    // --- Step 6: 关闭文档 ---
    doc.close(SaveOptions.DONOTSAVECHANGES);

    // 恢复对话框设置：锁已保证串行，此处恢复不影响后续照片，
    // 且避免批处理后用户手动使用 PS 时对话框被静默
    app.displayDialogs = DialogModes.ALL;
    $.writeln("LrEAS: Done");
})();
JSXEND

log "JSX script created (action=$ACTION_SET/$ACTION_NAME)"

# 创建 AppleScript 启动文件
# with timeout 包裹 do javascript：大文件处理不受 Apple Event 默认 2 分钟超时限制
ASCPT_FILE="/tmp/lreas_launch_$$.scpt"
python3 -c "
scpt = 'with timeout of 1800 seconds\n'
scpt += '  tell application \"Adobe Photoshop $PS_VERSION\"\n'
scpt += '    activate\n'
scpt += '    set jsCode to (read POSIX file \"$JSX_FILE\" as \u00abclass utf8\u00bb)\n'
scpt += '    do javascript jsCode\n'
scpt += '  end tell\n'
scpt += 'end timeout\n'
with open('$ASCPT_FILE', 'w') as f:
    f.write(scpt)
"

log "Launching Photoshop (PS $PS_VERSION)..."
PS_RESULT=1
ATTEMPT=0
while [ $ATTEMPT -lt $PS_RETRIES ]; do
    ATTEMPT=$((ATTEMPT + 1))
    osascript "$ASCPT_FILE" 2>> "$LOGFILE"
    PS_RESULT=$?
    if [ $PS_RESULT -eq 0 ]; then
        break
    fi
    log "WARNING: osascript attempt $ATTEMPT/$PS_RETRIES failed (exit $PS_RESULT), retrying in 5s"
    sleep 5
done
log "Photoshop exit code: $PS_RESULT (attempts: $ATTEMPT)"

if [ -f "$OUTPUT_FILE" ]; then
    OUT_SIZE=$(stat -f%z "$OUTPUT_FILE" 2>/dev/null || echo "unknown")
    SIZE_MB=$((OUT_SIZE / 1048576))
    log "SUCCESS: ${SIZE_MB}MB: $OUTPUT_FILE"
    notify "Done! ${SIZE_MB}MB: ${FILENAME}_${ACTION_NAME}.jpg"
    # 仅在输出确认生成后才删除原始文件，避免处理失败导致照片丢失
    rm -f "$INPUT_FILE"
    log "Deleted original: $INPUT_FILE"
else
    log "ERROR: Output not found — original file KEPT for manual retry: $INPUT_FILE"
    notify "Error: Output not created (original kept)"
fi

# 删除临时 PSD
PSD_FILE="$DIRNAME/${FILENAME}.psd"
if [ -f "$PSD_FILE" ]; then
    rm -f "$PSD_FILE"
    log "Deleted temp PSD: $PSD_FILE"
fi

rm -f "$JSX_FILE" "$ASCPT_FILE"
}

# 逐张处理本批全部文件（LR 每批只调用一次本脚本，路径在 $1 $2 $3 ...）
for INPUT_FILE in "$@"; do
    process_one
done

log "=== Done ==="

#!/bin/bash
# Interactive script to queue MP4 downloads sequentially (no parallel DL)
# Allows queuing new URLs anytime while a download is in progress.
# Usage: ./interactive_dl.sh

MP4_DIR="/mnt/d/Youtube"
LOG_FILE="$HOME/youtube/logs/archive.txt"
COOKIES_FILE="$HOME/youtube/cookies.txt"

mkdir -p "$MP4_DIR"
mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"

YTDLP_OPTS=(
    -f "bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]"
    --merge-output-format mp4
    --download-archive "$LOG_FILE"
    -o "$MP4_DIR/%(title).50s-%(id)s.%(ext)s"

    --sleep-requests 1.5
    --sleep-interval 3
    --max-sleep-interval 8
    --limit-rate 10M

    --user-agent "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
)

if [ -f "$COOKIES_FILE" ]; then
    echo "🍪 Using cookies from $COOKIES_FILE"
    YTDLP_OPTS+=(--cookies "$COOKIES_FILE")
fi

AVAILABLE_TARGET=$(yt-dlp --list-impersonate-targets 2>/dev/null | grep -E "chrome" | head -n 1 | awk '{print $1}')
if [ -n "$AVAILABLE_TARGET" ]; then
    echo "🎭 Using impersonate target: $AVAILABLE_TARGET"
    YTDLP_OPTS+=(--impersonate "$AVAILABLE_TARGET")
fi

TMP_DIR=$(mktemp -d)
QUEUE_FIFO="$TMP_DIR/queue.fifo"
QUEUE_LIST="$TMP_DIR/pending_urls.txt"
CURRENT_FILE="$TMP_DIR/current_url.txt"
WORKER_LOG="$TMP_DIR/worker.log"
STOP_FLAG="$TMP_DIR/stop.flag"
WORKER_PID=""

mkfifo "$QUEUE_FIFO"
touch "$QUEUE_LIST" "$CURRENT_FILE" "$WORKER_LOG"

# ワーカー側のFD 3でFIFOを開きっぱなしにし、ライター側のブロッキングやEOFを防ぐ
exec 3<>"$QUEUE_FIFO"

cleanup() {
    echo ""
    echo "🛑 Shutting down downloader..."
    touch "$STOP_FLAG"
    exec 3>&- 2>/dev/null || true
    if [ -n "$WORKER_PID" ] && kill -0 "$WORKER_PID" 2>/dev/null; then
        # 子プロセス（yt-dlp等）も含めて終了
        pkill -P "$WORKER_PID" 2>/dev/null || true
        wait "$WORKER_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP_DIR"
    echo "👋 Exited cleanly."
}
trap cleanup EXIT INT TERM

print_queue_status() {
    local current
    current=$(cat "$CURRENT_FILE" 2>/dev/null)
    echo "--- 📋 Queue Status ---"
    if [ -n "$current" ]; then
        echo "▶️  Downloading now: $current"
    else
        echo "▶️  Downloading now: (idle)"
    fi
    if [ -s "$QUEUE_LIST" ]; then
        echo "⏳ Waiting in queue:"
        nl -w2 -s'. ' "$QUEUE_LIST"
    else
        echo "⏳ Waiting in queue: (none)"
    fi
    echo "---------------------"
}

download_worker() {
    while true; do
        [ -f "$STOP_FLAG" ] && break

        if ! IFS= read -r next_url <&3; then
            break
        fi

        [ -f "$STOP_FLAG" ] && break
        [ -z "$next_url" ] && continue

        # 待機リストから先頭（一致するURL）を1件削除し、現在DL中として記録
        awk -v target="$next_url" '
            BEGIN { removed = 0 }
            !removed && $0 == target { removed = 1; next }
            { print }
        ' "$QUEUE_LIST" > "$QUEUE_LIST.tmp" && mv "$QUEUE_LIST.tmp" "$QUEUE_LIST"
        printf "%s\n" "$next_url" > "$CURRENT_FILE"

        printf "\n⬇️  [Worker] Starting: %s\n" "$next_url" > "$WORKER_LOG"
        # yt-dlp の詳細ログは WORKER_LOG へ逃がし、入力プロンプトの邪魔をしないようにする
        yt-dlp --newline "${YTDLP_OPTS[@]}" "$next_url" >> "$WORKER_LOG" 2>&1
        exit_code=$?

        : > "$CURRENT_FILE"

        if [[ $exit_code -eq 0 ]]; then
            printf "✅ [Worker] Completed: %s\n🔗 URL: " "$next_url"
        else
            printf "⚠️  [Worker] Exit code %d (see %s): %s\n🔗 URL: " "$exit_code" "$WORKER_LOG" "$next_url"
        fi
    done
}

# ワーカーを別プロセスグループで起動し、端末の Ctrl+C が直接 yt-dlp だけを殺してループが壊れるのを防ぐ
setsid bash -c '
    source /dev/stdin
' <<EOF &
WORKER_PID=$!
EOF
# ※ subshellだと変数スコープが分かれるため、シンプルにバックグラウンド起動する形にします

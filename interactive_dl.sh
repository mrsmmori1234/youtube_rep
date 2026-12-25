#!/bin/bash
# Interactive script to queue MP4 downloads sequentially (no parallel DL)
# Allows queuing new URLs anytime while a download is in progress.
# Usage: ./interactive_dl.sh

MP4_DIR="/mnt/d/Youtube/interactive_dl"
LOG_FILE="$HOME/youtube/logs/archive.txt"
COOKIES_FILE="$HOME/youtube/cookies.txt"

mkdir -p "$MP4_DIR"
mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"

# ---------- 基本オプション設定 ----------
YTDLP_OPTS=(
    # 音声欠損を防ぐため m4a 固定だけでなく全音声ストリーム結合・フォールバックを許可
    -f "bv*[ext=mp4]+ba[ext=m4a]/bv*+ba/b"
    --merge-output-format mp4
    --remux-video mp4
    --audio-multistreams
    --download-archive "$LOG_FILE"
    -o "$MP4_DIR/%(title).50s-%(id)s.%(ext)s"

    # --- 429 Error / BAN対策（レートリミット・ウェイト） ---
    --sleep-requests 1.5
    --sleep-interval 3
    --max-sleep-interval 8
    --limit-rate 10M

    # --- ブラウザヘッダー設定 ---
    --user-agent "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
)

# ---------- Cookiesの適用 ----------
if [ -f "$COOKIES_FILE" ]; then
    echo "🍪 Using cookies from $COOKIES_FILE"
    YTDLP_OPTS+=(--cookies "$COOKIES_FILE")
fi

# ---------- Impersonate ターゲットの判定 ----------
AVAILABLE_TARGET=$(yt-dlp --list-impersonate-targets 2>/dev/null | grep -E "chrome" | head -n 1 | awk '{print $1}')

if [ -n "$AVAILABLE_TARGET" ]; then
    echo "🎭 Using impersonate target: $AVAILABLE_TARGET"
    YTDLP_OPTS+=(--impersonate "$AVAILABLE_TARGET")
fi

# ---------- キュー・ワーカー管理用の一時領域 ----------
TMP_DIR=$(mktemp -d)
QUEUE_FIFO="$TMP_DIR/queue.fifo"
QUEUE_LIST="$TMP_DIR/pending_urls.txt"
CURRENT_FILE="$TMP_DIR/current_url.txt"
WORKER_LOG="$TMP_DIR/worker.log"
STOP_FLAG="$TMP_DIR/stop.flag"
WORKER_PID=""

mkfifo "$QUEUE_FIFO"
touch "$QUEUE_LIST" "$CURRENT_FILE" "$WORKER_LOG"

cleanup() {
    echo ""
    echo "🛑 Shutting down downloader..."
    touch "$STOP_FLAG"
    exec 9>&- 2>/dev/null || true
    if [ -n "$WORKER_PID" ] && kill -0 "$WORKER_PID" 2>/dev/null; then
        pkill -P "$WORKER_PID" 2>/dev/null || true
        kill "$WORKER_PID" 2>/dev/null || true
        wait "$WORKER_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP_DIR"
    echo "👋 Exited cleanly."
}
trap cleanup EXIT INT TERM

print_queue_status() {
    local current
    current=$(cat "$CURRENT_FILE" 2>/dev/null)
    echo ""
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

check_audio_and_archive() {
    local url="$1"
    local video_id out_file audio_count

    command -v ffprobe >/dev/null 2>&1 || return 0

    video_id=$(yt-dlp --get-id "$url" 2>/dev/null | head -n 1)
    [ -z "$video_id" ] && return 0

    out_file=$(ls -t "$MP4_DIR"/*-"$video_id".mp4 2>/dev/null | head -n 1)
    [ -z "$out_file" ] && return 0

    audio_count=$(ffprobe -v error -select_streams a -show_entries stream=codec_type -of csv=p=0 "$out_file" 2>/dev/null | wc -l)
    if [ "$audio_count" -eq 0 ]; then
        # archive.txt から該当IDを除外して次回スキップを防止
        if [ -f "$LOG_FILE" ]; then
            grep -v " ${video_id}\$" "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
        fi
        return 1
    fi
    return 0
}

download_worker() {
    while IFS= read -r next_url; do
        [ -f "$STOP_FLAG" ] && break
        [ -z "$next_url" ] && continue

        awk -v target="$next_url" '
            BEGIN { removed = 0 }
            !removed && $0 == target { removed = 1; next }
            { print }
        ' "$QUEUE_LIST" > "$QUEUE_LIST.tmp" && mv "$QUEUE_LIST.tmp" "$QUEUE_LIST"
        printf "%s\n" "$next_url" > "$CURRENT_FILE"

        {
            echo ""
            echo "=== [$(date '+%H:%M:%S')] Starting: $next_url ==="
        } >> "$WORKER_LOG"

        yt-dlp --newline "${YTDLP_OPTS[@]}" "$next_url" >> "$WORKER_LOG" 2>&1
        exit_code=$?

        : > "$CURRENT_FILE"

        if [[ $exit_code -eq 0 ]]; then
            if check_audio_and_archive "$next_url"; then
                printf "\n✅ Completed (audio OK): %s\n🔗 URL: " "$next_url"
            else
                printf "\n🔇 Completed WITHOUT audio (removed from archive, see %s): %s\n🔗 URL: " "$WORKER_LOG" "$next_url"
            fi
        else
            printf "\n⚠️  Failed (code %d, log: %s): %s\n🔗 URL: " "$exit_code" "$WORKER_LOG" "$next_url"
        fi
    done
}

# ワーカーをバックグラウンド起動し、FIFO書き込み側をFD 9で保持
download_worker < "$QUEUE_FIFO" &
WORKER_PID=$!
exec 9>"$QUEUE_FIFO"

echo ""
echo "=========================================================="
echo "🎬 Interactive YouTube MP4 Queue Downloader"
echo "   - Downloads run ONE BY ONE (never in parallel)"
echo "   - Paste/type new URLs anytime, even while downloading"
echo "   - Commands: 'ls' or 'queue' (show status), 'log' (tail log)"
echo "   - Press Enter (empty) or type 'q' to quit"
echo "=========================================================="

while true; do
    if ! IFS= read -r -p "🔗 URL: " url; then
        break
    fi

    url="${url#"${url%%[![:space:]]*}"}"
    url="${url%"${url##*[![:space:]]}"}"
    url="${url%\"}"
    url="${url#\"}"
    url="${url%\'}"
    url="${url#\'}"

    if [ -z "$url" ] || [[ "$url" =~ ^(q|quit|exit)$ ]]; then
        break
    fi

    if [[ "$url" =~ ^(ls|list|queue|status)$ ]]; then
        print_queue_status
        continue
    fi

    if [[ "$url" == "log" ]]; then
        echo "--- 📜 Recent Worker Log (last 20 lines) ---"
        tail -n 20 "$WORKER_LOG" 2>/dev/null || true
        echo "-------------------------------------------"
        continue
    fi

    if grep -Fxq -- "$url" "$QUEUE_LIST"; then
        echo "⏭️  Already waiting in queue: $url"
        continue
    fi

    if [ -s "$CURRENT_FILE" ] && grep -Fxq -- "$url" "$CURRENT_FILE"; then
        echo "⏭️  Currently downloading: $url"
        continue
    fi

    echo "$url" >> "$QUEUE_LIST"
    printf "%s\n" "$url" >&9
    pending_count=$(wc -l < "$QUEUE_LIST")
    echo "📥 Queued ($pending_count waiting): $url"
done

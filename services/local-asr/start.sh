#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PID_FILE="$SCRIPT_DIR/.server.pid"
LOG_FILE="$SCRIPT_DIR/server.log"
HOST="${LOCAL_ASR_HOST:-127.0.0.1}"
PORT="${LOCAL_ASR_PORT:-19527}"

detect_python() {
    if [ -n "${PYTHON_BIN:-}" ] && [ -x "$PYTHON_BIN" ]; then
        echo "$PYTHON_BIN"
        return 0
    fi
    for candidate in \
        "$HOME/miniconda3/envs/lingnan-asr/bin/python" \
        "$HOME/anaconda3/envs/lingnan-asr/bin/python" \
        "$HOME/miniforge3/envs/lingnan-asr/bin/python" \
        "$HOME/miniconda3/envs/sci/bin/python" \
        "$HOME/anaconda3/envs/sci/bin/python" \
        "$(command -v python3 2>/dev/null || true)"; do
        if [ -n "$candidate" ] && [ -x "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

PYTHON_EXEC="$(detect_python || true)"

# Already running?
if [ -f "$PID_FILE" ]; then
    PID=$(cat "$PID_FILE")
    if kill -0 "$PID" 2>/dev/null; then
        echo "Server already running (PID $PID)"
        exit 0
    fi
    rm -f "$PID_FILE"
fi

if [ -z "$PYTHON_EXEC" ]; then
    echo "Error: Python interpreter not found. Set PYTHON_BIN or install Python 3.11+."
    exit 1
fi

echo "Starting local MLX ASR server on ${HOST}:${PORT} using ${PYTHON_EXEC}..."
cd "$SCRIPT_DIR"
nohup "$PYTHON_EXEC" -m uvicorn server:app \
    --host "$HOST" \
    --port "$PORT" \
    --log-level info \
    > "$LOG_FILE" 2>&1 &

echo $! > "$PID_FILE"
echo "Server started (PID $(cat "$PID_FILE")), log: $LOG_FILE"

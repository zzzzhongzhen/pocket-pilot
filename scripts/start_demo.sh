#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAN_IP="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo '127.0.0.1')"

echo "============================================================"
echo " PocketPilot 一键演示启动脚本"
echo "============================================================"
echo "1) 后端监听地址: http://0.0.0.0:8000 (局域网: http://${LAN_IP}:8000)"
echo "2) iOS 模拟器运行: cd app && flutter run"
echo "3) iPhone 真机运行:"
echo "   cd app && flutter run --release --dart-define=API_BASE_URL=http://${LAN_IP}:8000"
echo "============================================================"

if [ ! -f "${ROOT_DIR}/backend/.env" ]; then
  echo "[提示] 未检测到 backend/.env，请先参考 backend/.env.example 配置模型 API Key。"
fi

cd "${ROOT_DIR}/backend"
exec uv run uvicorn app.main:app --host 0.0.0.0 --port 8000 --reload

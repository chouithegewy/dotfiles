#!/usr/bin/env bash
# Serve build.sh's output to the Chromebook (port 8000) and accept its stock
# firmware backup (port 8001). Ctrl+C stops both.
#   bash serve.sh SERVE_DIR BACKUP_DIR [BIND_IP]
set -euo pipefail
SERVE=${1:?usage: serve.sh SERVE_DIR BACKUP_DIR [BIND_IP]}
BACKUP=${2:?usage: serve.sh SERVE_DIR BACKUP_DIR [BIND_IP]}
IP=${3:-$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')}
[[ -n $IP ]] || { echo "couldn't work out this PC's LAN IP; pass it as the 3rd argument"; exit 1; }
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "$BACKUP"

python3 -I -m http.server 8000 --bind "$IP" --directory "$SERVE" &
P1=$!
python3 -I "$HERE/upload_server.py" "$BACKUP" "$IP" 8001 &
P2=$!
trap 'kill $P1 $P2 2>/dev/null' EXIT INT TERM

echo
echo "Serving $SERVE on http://$IP:8000, firmware backups -> $BACKUP"
echo "On the Chromebook (chronos console):"
echo "  cd /tmp && curl -O http://$IP:8000/prep.sh && sudo PC=http://$IP bash prep.sh"
echo "If it can't connect: sudo ufw allow 8000:8001/tcp"
wait

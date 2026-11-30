#!/usr/bin/env bash
# Copies what exists only on this VM to the backups bucket (see infra/backups.tf).
# Runs ON THE VM as root, every night, from climate-backup.timer.
# Usage: backup.sh [bucket]   (default: <project-id>-climate-backups, the name Terraform gives the bucket)
#
#   gs://<bucket>/db/<UTC time>/climate.db.gz   consistent copy of the SQLite database (history, sessions)
#   gs://<bucket>/db/<UTC time>/access.json     the users approved in the Telegram bot
#   gs://<bucket>/certs/<UTC time>/certs.tgz    CA and broker certificates and the MQTT password file,
#                                               only when they differ from the last copy
#
# The copies under db/ expire after 30 days (a rule of the bucket). A failed run is reported to the admins
# in Telegram and leaves the systemd unit in the failed state.
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)" # /opt/climate
STATE_DIR="${STATE_DIR:-/var/lib/climate-backup}"
VOLUME=climate_climate-data # <compose project>_<volume>
export PATH="$PATH:/snap/bin" # gcloud is a snap on the Ubuntu images

umask 077
work="$(mktemp -d)"

# Tells every admin in Telegram. It never fails: it runs while the script is already failing.
notify() {
  local token chat
  token="$(sed -n 's/^TELEGRAM_BOT_TOKEN=//p' "$APP_DIR/.env")" || return 0
  # shellcheck disable=SC2046 # the chat IDs are plain numbers
  for chat in $(sed -n 's/^TELEGRAM_ADMIN_CHAT_IDS=//p' "$APP_DIR/.env" | tr ',' ' '); do
    # The token goes in through stdin, so it never shows up in the process list.
    curl -fsS --max-time 20 --config - --data-urlencode "chat_id=$chat" --data-urlencode "text=$1" >/dev/null <<EOF || true
url = "https://api.telegram.org/bot${token}/sendMessage"
EOF
  done
}

# Runs on every exit: removes the temporary files and reports a failure, whatever caused it.
on_exit() {
  local code=$?
  rm -rf "$work"
  if [ "$code" -ne 0 ]; then
    notify "The climate backup failed on $(hostname). Details: journalctl -u climate-backup"
  fi
}
trap on_exit EXIT

if [ $# -ge 1 ]; then
  BUCKET="$1"
else
  project="$(curl -fsS -H 'Metadata-Flavor: Google' http://metadata.google.internal/computeMetadata/v1/project/project-id)"
  BUCKET="$project-climate-backups"
fi
stamp="$(date -u +%Y-%m-%dT%H-%M-%SZ)"
data="$(docker volume inspect --format '{{ .Mountpoint }}' "$VOLUME")"

# 1. The database. .backup is the online backup of SQLite: a consistent copy while the service keeps writing.
# A plain cp of a database in WAL mode can miss the newest rows or be damaged.
sqlite3 -cmd '.timeout 10000' "$data/climate.db" ".backup '$work/climate.db'"
check="$(sqlite3 "$work/climate.db" 'PRAGMA integrity_check')"
if [ "$check" != ok ]; then
  echo "the copy of the database is damaged: $check" >&2
  exit 1
fi
rows="$(sqlite3 "$work/climate.db" 'SELECT count(*) FROM readings')"
gzip -c "$work/climate.db" >"$work/climate.db.gz"
gcloud storage cp --quiet "$work/climate.db.gz" "gs://$BUCKET/db/$stamp/climate.db.gz"

# 2. The users approved in the bot.
if [ -f "$data/access.json" ]; then
  gcloud storage cp --quiet "$data/access.json" "gs://$BUCKET/db/$stamp/access.json"
fi

# 3. The CA and broker certificates and the MQTT password file change about once in two years, so they are
# copied only when they differ from the last copy.
files=(certs/ca.crt certs/server.crt certs/server.key mosquitto/passwd)
digest="$(cd "$APP_DIR" && sha256sum "${files[@]}" | sha256sum | cut -d' ' -f1)"
mkdir -p "$STATE_DIR"
if [ "$digest" != "$(cat "$STATE_DIR/certs.sha256" 2>/dev/null || true)" ]; then
  tar -czf "$work/certs.tgz" -C "$APP_DIR" "${files[@]}"
  gcloud storage cp --quiet "$work/certs.tgz" "gs://$BUCKET/certs/$stamp/certs.tgz"
  echo "$digest" >"$STATE_DIR/certs.sha256"
fi

echo "backup $stamp done: $rows readings, gs://$BUCKET/db/$stamp/"

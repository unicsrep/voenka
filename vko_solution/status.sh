#!/usr/bin/env bash
set -uo pipefail
DIR_BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_DIR="$DIR_BASE/run"

printf "%-19s | %-16s | %-10s\n" "ЮНИТ" "СТАТУС" "PID"
printf "%-15s | %-10s | %-10s\n" "---------------" "----------" "----------"

shopt -s nullglob
for lock_file in "$RUN_DIR"/*.lock; do
  u=$(basename "$lock_file" .lock)
  
  # Извлекаем ТОЛЬКО цифры, игнорируем \n и пробелы
  pid=$(grep -oE '[0-9]+' "$lock_file" 2>/dev/null | head -1)
  [[ -z "$pid" ]] && pid="?"

  # Проверяем живость с fallback для WSL
  is_alive=false
  if kill -0 "$pid" 2>/dev/null; then
    is_alive=true
  elif [[ -d "/proc/$pid" ]]; then # WSL-фоллбэк
    is_alive=true
  fi

  if $is_alive; then
    printf "%-15s | %-10s | %-10s\n" "$u" "ACTIVE" "$pid"
  else
    printf "%-15s | %-10s | %-10s\n" "$u" "STALE" "$pid"
  fi
done
shopt -u nullglob

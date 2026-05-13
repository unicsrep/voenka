#!/usr/bin/env bash
set -uo pipefail
DIR_BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_DIR="$DIR_BASE/run"

UNIT="${1:-}"
[[ -z "$UNIT" ]] && { echo "Использование: $0 <юнит|all>"; exit 1; }

stop_unit() {
  local u=$1
  local lock="$RUN_DIR/${u}.lock"

  if [[ ! -f "$lock" ]]; then
    echo "$u не запущен (lock отсутствует)"
    return 0
  fi

  # Безопасное извлечение PID (только цифры)
  local pid=$(grep -oE '[0-9]+' "$lock" 2>/dev/null | head -1)

  if [[ -z "$pid" ]]; then
    echo "Очистка stale lock для $u (PID пуст)"
    rm -f "$lock"; return 0
  fi

  echo "Остановка $u (PID: $pid)..."
  
  # 1. Вежливое завершение (SIGTERM)
  kill -TERM "$pid" 2>/dev/null
  sleep 0.5

  # 2. Если игнорирует SIGTERM → принудительно (SIGKILL)
  if kill -0 "$pid" 2>/dev/null; then
    echo "$u не отвечает, принудительное завершение"
    kill -KILL "$pid" 2>/dev/null
    sleep 0.3
  fi

  rm -f "$lock"
  echo "$u остановлен"
}

if [[ "$UNIT" == "all" ]]; then
  # Обратный порядок: боевые юниты → маршрутизатор → КП
  for u in zrdn-3 zrdn-2 zrdn-1 spro rls-3 rls-2 rls-1 dispatcher; do
    stop_unit "$u"
  done
else
  stop_unit "$UNIT"
fi

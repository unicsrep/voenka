#!/usr/bin/env bash
set -uo pipefail
DIR_BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_DIR="$DIR_BASE/run"
mkdir -p "$RUN_DIR"

UNIT="${1:-}"
[[ -z "$UNIT" ]] && { echo "Использование: $0 <юнит|all>"; exit 1; }

# Маппинг имён к скриптам (легко расширить)
declare -A SCRIPTS=(
  [dispatcher]="$DIR_BASE/router/dispatcher.sh"
  [rls-1]="$DIR_BASE/units/rls-1/bin/run.sh"
  [rls-2]="$DIR_BASE/units/rls-2/bin/run.sh"
  [rls-3]="$DIR_BASE/units/rls-3/bin/run.sh"
  [spro]="$DIR_BASE/units/spro/bin/run.sh"
  [zrdn-1]="$DIR_BASE/units/zrdn-1/bin/run.sh"
  [zrdn-2]="$DIR_BASE/units/zrdn-2/bin/run.sh"
  [zrdn-3]="$DIR_BASE/units/zrdn-3/bin/run.sh"
  [kp]="$DIR_BASE/units/kp/bin/run.sh"
)

start_unit() {
  local u=$1
  local script="${SCRIPTS[$u]:-}"
  local lock="$RUN_DIR/${u}.lock"

  if [[ -z "$script" ]]; then echo "Неизвестный юнит: $u"; return 1; fi
  if [[ ! -x "$script" ]]; then echo "Скрипт не найден или не исполняемый: $script"; return 1; fi

  # Проверка на уже запущенный процесс
  if [[ -f "$lock" ]]; then
    local pid=$(<"$lock" 2>/dev/null)
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      echo "$u уже запущен (PID: $pid)"; return 0
    fi
    rm -f "$lock" # Очистка stale lock
  fi

  echo "Запуск $u..."
  if [[ "$u" == "kp" ]]; then
    # КП интерактивный, запускаем в текущем терминале
    exec bash "$script"
  else
    bash "$script" > /dev/null 2>&1 &
    sleep 0.3
    if [[ -f "$lock" ]]; then
      echo "$u запущен (PID: $(<"$lock"))"
    else
      echo "Ошибка запуска $u (проверьте права/зависимости)"
    fi
  fi
}

if [[ "$UNIT" == "all" ]]; then
  for u in dispatcher rls-1 rls-2 rls-3 spro zrdn-1 zrdn-2 zrdn-3; do
    start_unit "$u"
  done
  echo -e "\nКП ВКО интерактивный. Для запуска выполните отдельно: ./start.sh kp"
else
  start_unit "$UNIT"
fi

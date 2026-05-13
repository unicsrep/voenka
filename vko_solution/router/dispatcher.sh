#!/usr/bin/env bash
set -eo pipefail

# Проверки окружения (по ТЗ)
[[ "$EUID" -eq 0 ]] && { echo "ERR: Запуск от root запрещён"; exit 1; }
[[ "$(uname -s)" != "Linux" ]] && { echo "ERR: Требуется Linux"; exit 1; }
[[ -z "${BASH_VERSION:-}" ]] && { echo "ERR: Требуется Bash"; exit 1; }

DIR_BASE="$(cd "$(dirname "$0")" && pwd)/.."
echo $DIR_BASE
TARGETS_DIR="/tmp/GenTargets/Targets"
STATE_MARKER="$DIR_BASE/run/dispatcher.marker"
LOCK_FILE="$DIR_BASE/run/dispatcher.lock"
CONFIG_FILE="$DIR_BASE/config/units.conf"

mkdir -p "$DIR_BASE/run"
touch "$STATE_MARKER"

# Блокировка второго экземпляра
exec 9>"$LOCK_FILE"
flock -n 9 || { echo "ERR: Диспетчер уже запущен"; exit 1; }
echo $$ >&9
trap 'rm -f "$LOCK_FILE"; echo "[DISPATCHER] Остановка"; exit 0' EXIT INT TERM

# Декодирование ID (ваша логика, адаптирована под безопасность)
decode_id() {
    local name="$(basename "$1")" Tid_hex=""
    for ((i=2; i<${#name}; i+=4)); do
        Tid_hex="${Tid_hex}${name:$i:2}"
    done
    # xxd может выводить бинарный вывод, оборачиваем в переменную
    printf '%s' "$(echo "${Tid_hex}" | xxd -p -r 2>/dev/null)"
}

# Парсинг координат (устойчив к разному количеству пробелов)
parse_coords() {
    awk '
    { for(i=1;i<=NF;i++) { if($i=="X:") x=$(i+1); if($i=="Y:") y=$(i+1) } }
    END { print x, y }
    ' "$1" 2>/dev/null
}

# Расстояние (евклидово, абстракция скорости по ТЗ)
calc_dist() {
    awk -v x1="$1" -v y1="$2" -v x2="$3" -v y2="$4" \
    'BEGIN { printf "%.0f", sqrt((x2-x1)**2 + (y2-y1)**2) }'
}

echo "[DISPATCHER] Запуск. Мониторинг: $TARGETS_DIR"

# Загрузка зон юнитов
# Формат units.conf: UNIT_NAME X Y RADIUS
declare -a ZONES=()
if [[ -f "$CONFIG_FILE" ]]; then
    # Читаем только нужные столбцы, игнорируем комментарии и пустые строки
    while IFS=' ' read -r name type x y radius ammo _; do
        name="${name//$'\r'/}"  # Защита от Windows-строк
        [[ "$name" =~ ^#.*$ || -z "$name" || -z "$radius" ]] && continue
        ZONES+=("$name $x $y $radius")
    done < "$CONFIG_FILE"
    echo "[DISPATCHER] Загружено зон: ${#ZONES[@]}"
else
    echo "[WARN] $CONFIG_FILE не найден. Маршрутизация отключена."
fi

# Основной цикл
while true; do
    # Ищем файлы, появившиеся с последней проверки, и сортируем их от старых к новым
    mapfile -t NEW_FILES < <(
        find "$TARGETS_DIR" -type f -newer "$STATE_MARKER" -name '??????????*' \
        -printf '%T@ %p\n' 2>/dev/null | sort -g | awk '{print $2}'
    )

    for file in "${NEW_FILES[@]}"; do
        [[ -f "$file" ]] || continue

        # Пропускаем файлы, записанные менее 0.5 сек назад (защита от race-condition генератора)
        file_mtime=$(stat -c %Y "$file" 2>/dev/null || echo 0)
        now=$(date +%s)
        (( now - file_mtime < 1 )) && continue

        id=$(decode_id "$file")
        [[ -z "$id" ]] && continue

        read -r tx ty < <(parse_coords "$file")
        [[ -z "$tx" || -z "$ty" ]] && continue

        # Проверка попадания в зоны видимости
        for zone in "${ZONES[@]}"; do
            read -r unit_name ux uy uradius <<< "$zone"
            dist=$(calc_dist "$tx" "$ty" "$ux" "$uy")

            if (( dist <= uradius )); then
                dest_dir="$DIR_BASE/units/$unit_name/inbox"
                mkdir -p "$dest_dir"
                # Копируем в inbox юнита. Файлы в /tmp не трогаем!
                cp -a "$file" "$dest_dir/$(basename "$file")" 2>/dev/null

                 # Логирование маршрутизации
                decoded_id=$(decode_id "$file")
                log_ts=$(date +"%d.%m %H:%M:%S:%3N")
                log_msg="$log_ts | ROUTER | Цель $decoded_id → $unit_name | Коорд: $tx $ty"
                
                mkdir -p "$DIR_BASE/logs"
                echo "$log_msg" >> "$DIR_BASE/logs/dispatcher.log"
                
                # Простая ротация (храним последние 5000 записей ~40 мин работы)
                if [[ $(wc -l < "$DIR_BASE/logs/dispatcher.log") -gt 5000 ]]; then
                    tail -n 4000 "$DIR_BASE/logs/dispatcher.log" > "${DIR_BASE/logs/dispatcher.log}.tmp" && \
                    mv "${DIR_BASE/logs/dispatcher.log}.tmp" "$DIR_BASE/logs/dispatcher.log"
                fi
            fi
        done
    done

    # Обновляем маркер. В следующем цикле find пропустит всё, что уже обработано
    touch "$STATE_MARKER"
    sleep 0.5
done

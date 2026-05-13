#!/usr/bin/env bash
set -eo pipefail

# Проверки окружения (по ТЗ)
[[ "$EUID" -eq 0 ]] && { echo "ERR: Запуск от root запрещён"; exit 1; }
[[ -z "${BASH_VERSION:-}" ]] && { echo "ERR: Требуется Bash"; exit 1; }
[[ "$(uname -s)" != "Linux" ]] && { echo "ERR: Требуется Linux"; exit 1; }

DIR_BASE="$(cd "$(dirname "$0")" && pwd)/../../.."
DIR_UNIT="$DIR_BASE/units/rls-2"
COMP="RLS-2"

rm -rf "$DIR_UNIT/"{inbox,processed,state}/*

source "$DIR_BASE/lib/unit_core.sh"
core_init "$COMP" "$DIR_UNIT"
secret_init

# Загрузка параметров текущего юнита из units.conf
CONFIG_FILE="$DIR_BASE/config/units.conf"
read -r _ _ MY_X MY_Y MY_RADIUS _ < <(awk -v u="$COMP" '$1==u {print $1, $2, $3, $4, $5, $6}' "$CONFIG_FILE")

if [[ -z "$MY_X" ]]; then
    echo "[ERR] $COMP не найден в $CONFIG_FILE"; exit 1
fi

# Координаты СПРО (нужны для проверки направления ББ_БР)
read -r _ _ SPRO_X SPRO_Y _ _ < <(awk '$1=="SPRO" {print $1, $2, $3, $4, $5, $6}' "$CONFIG_FILE")
[[ -z "$SPRO_X" ]] && echo "[WARN] Координаты spro не найдены в конфиге"

core_log "Запуск системы | Коорд: $MY_X $MY_Y | Радиус: $MY_RADIUS"

LOCK="$DIR_BASE/run/${COMP,,}.lock"
exec 9>"$LOCK"
flock -n 9 || { echo "ERR: $COMP уже запущен"; exit 1; }
echo $$ >&9
trap 'rm -f "$LOCK"; core_log "Остановка"; exit 0' EXIT INT TERM

core_log "Запуск системы"

while true; do
    # Сортируем файлы в inbox по времени модификации (от старых к новым)
    mapfile -t sorted_files < <(find "$DIR_UNIT/inbox" -maxdepth 1 -type f -name '??????????*' -printf '%T@ %p\n' 2>/dev/null | sort -g | awk '{print $2}')

    for file in "${sorted_files[@]}"; do
        [[ -f "$file" ]] || continue
        fname="$(basename "$file")"
        id="$(decode_target_id "$file")"
        read -r tx ty < <(parse_target_coords "$file")
        [[ -z "$tx" || -z "$ty" ]] && { rm -f "$file"; continue; }

        # Если цель уже обработана (2-я засечка была), пропускаем (ТЗ: "Цель не сопровождается")
        [[ -f "$DIR_UNIT/state/${id}.finished" ]] && { rm -f "$file"; continue; }

        state_file="$DIR_UNIT/state/${id}.cache"
        # Получаем mtime файла с точностью до наносекунд (fallback до секунд, если ФС не поддерживает)
        file_mtime=$(stat -c %Y "$file")

        if [[ ! -f "$state_file" ]]; then
            # 1-я засечка
            echo "$tx $ty $file_mtime" > "$state_file"
            core_log "Обнаружена цель" "$id" "$tx $ty"
            send_to_kp "DETECTED" "$id" "$tx $ty"
        else
            # 2-я засечка
            read -r x1 y1 mtime1 < "$state_file"
            rm -f "$state_file"
            touch "$DIR_UNIT/state/${id}.finished" # Флаг завершения сопровождения

            mtime2="$file_mtime"

            # Расчёт dt (защита от dt=0 или отрицательного значения из-за погрешности ФС)
            dt=$(awk "BEGIN{d=$mtime2-$mtime1; printf \"%.3f\", (d>0.01 ? d : 0.5)}")

            # Абстракция скорости по ТЗ (расстояние между засечками)
            dist=$(awk -v x1="$x1" -v y1="$y1" -v x2="$tx" -v y2="$ty" \
                'BEGIN { printf "%.0f", sqrt((x2-x1)**2 + (y2-y1)**2) }')

            # Реальная скорость по ТЗ-интерпретации "разница координат / время"
            speed=$(awk -v d="$dist" -v t="$dt" 'BEGIN{printf "%.0f", d/t}')

            # Классификация по диапазонам
            if (( speed >= 8000 )); then type="ББ_БР"
            elif (( speed >= 250 )); then type="КР"
            elif (( speed >= 50 )); then type="САМОЛЁТ"
            else type="НЕИЗВ"; fi

            core_log "Классификация: $type (V≈$speed)" "$id" "$tx $ty"
            send_to_kp "CLASSIFIED" "$id" "$tx $ty" "TYPE=$type;V=$speed"

            # Проверка направления для Баллистических Ракет
            if [[ "$type" == "ББ_БР" && -n "$SPRO_X" ]]; then
                if core_check_direction_to_spro "$x1" "$y1" "$tx" "$ty" "$SPRO_X" "$SPRO_Y"; then
                    core_log "Цель движется в направлении СПРО" "$id" "$tx $ty"
                    send_to_kp "DIRECTION_SPRO" "$id" "$tx $ty" "ALERT=TRUE"
                fi
            fi
        fi

        # Перемещаем обработанный файл, очищая inbox
        mv "$file" "$DIR_UNIT/processed/" 2>/dev/null || rm -f "$file"
    done
    sleep 0.5
done

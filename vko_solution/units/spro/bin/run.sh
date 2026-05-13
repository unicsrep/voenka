#!/usr/bin/env bash
set -eo pipefail
DIR_BASE="$(cd "$(dirname "$0")" && pwd)/../../.."
DIR_UNIT="$DIR_BASE/units/spro"
COMP="SPRO"

rm -rf "$DIR_UNIT/"{inbox,processed,state}/*

source "$DIR_BASE/lib/unit_core.sh"
core_init "$COMP" "$DIR_UNIT" || exit 1
secret_init
mkdir -p "$DIR_UNIT/commands"

LOCK="$DIR_BASE/run/${COMP,,}.lock"
exec 9>"$LOCK"
flock -n 9 || { echo "ERR: $COMP уже запущен"; exit 1; }
echo $$ >&9
trap 'rm -f "$LOCK"; core_log "Остановка"; exit 0' EXIT INT TERM

# Загрузка параметров из конфига
CONFIG_FILE="$DIR_BASE/config/units.conf"
read -r _ _ MY_X MY_Y MY_RADIUS MAX_AMMO < <(awk -v u="$COMP" '$1==u {print $1,$2,$3,$4,$5,$6}' "$CONFIG_FILE")
MAX_AMMO=${MAX_AMMO:-10}

# Инициализация боекомплекта
AMMO_FILE="$DIR_UNIT/state/ammo"
[[ -f "$AMMO_FILE" ]] || echo "$MAX_AMMO" > "$AMMO_FILE"

# Таймаут ожидания исчезновения цели после выстрела (сек)
SHOT_TIMEOUT=3

core_log "Запуск | Коорд: $MY_X $MY_Y | Радиус: $MY_RADIUS | БК: $(cat "$AMMO_FILE")/$MAX_AMMO"
send_to_kp "AMMO_STATUS" "" "" "CURRENT=$(cat "$AMMO_FILE")/MAX=$MAX_AMMO"

# Основной цикл
while true; do
    # Проверка команд от КП (пополнение БК)
    for cmd_file in "$DIR_UNIT/commands"/*; do
        [[ -f "$cmd_file" ]] || continue
        cmd_content=$(<"$cmd_file")
        if [[ "$cmd_content" == "RELOAD" ]]; then
            echo "$MAX_AMMO" > "$AMMO_FILE"
            core_log "Боекомплект пополнен до $MAX_AMMO (команда КП)"
            send_to_kp "RELOAD_CONFIRMED" "" "" "COUNT=$MAX_AMMO"
            rm -f "$cmd_file"
        fi
    done

    # Мониторинг результатов стрельбы (таймаут-логика)
    for shot_file in "$DIR_UNIT/state"/*.shot; do
        [[ -f "$shot_file" ]] || continue
        s_id="$(basename "$shot_file" .shot)"
        shot_ts=$(cat "$shot_file")
        now=$(date +%s)

        # Проверяем, появилась ли цель снова в inbox после выстрела
        # Т.к. файлы в inbox имеют закодированные имена, декодируем их на лету
        is_active=0
        for inbox_file in "$DIR_UNIT/inbox"/*; do
            [[ -f "$inbox_file" ]] || continue
            inbox_id="$(decode_target_id "$inbox_file")"
            if [[ "$inbox_id" == "$s_id" ]]; then
                is_active=1
                break
            fi
        done

        if (( is_active )); then
            core_log "Промах. Цель продолжает генерироваться" "$s_id" ""
            send_to_kp "MISSED" "$s_id" ""
            rm -f "$shot_file"
            rm -f "$DIR_UNIT/state/${s_id}.finished"
            touch "$DIR_UNIT/state/${s_id}.re_engage"  # Флаг повторного захода без логов
        elif (( now - shot_ts >= SHOT_TIMEOUT )); then
            core_log "Цель уничтожена (отсутствие отметок > ${SHOT_TIMEOUT}с)" "$s_id" ""
            send_to_kp "DESTROYED" "$s_id" ""
            rm -f "$shot_file"
        fi
    done

    # Обработка целей (строгая сортировка по mtime для корректных засечек)
    mapfile -t sorted_files < <(find "$DIR_UNIT/inbox" -maxdepth 1 -type f -name '??????????*' -printf '%T@ %p\n' 2>/dev/null | sort -n | awk '{print $2}')

    for file in "${sorted_files[@]}"; do
        [[ -f "$file" ]] || continue
        id="$(decode_target_id "$file")"
        read -r tx ty < <(parse_target_coords "$file")
        [[ -z "$tx" || -z "$ty" ]] && { rm -f "$file"; continue; }

        is_reengaged=0
        [[ -f "$DIR_UNIT/state/${id}.re_engage" ]] && is_reengaged=1

        # Цель уже обработана И не в режиме повторного захода
        if [[ -f "$DIR_UNIT/state/${id}.finished" ]] && (( !is_reengaged )); then
            rm -f "$file"; continue
        fi

        state_file="$DIR_UNIT/state/${id}.cache"
        # Получаем mtime файла (время создания отметки генератором)
        file_mtime=$(stat -c %Y "$file")

        if [[ ! -f "$state_file" ]]; then
            # 1-я засечка
            echo "$tx $ty $file_mtime" > "$state_file"
            # Логируем ТОЛЬКО при первичном обнаружении
            if (( !is_reengaged )); then
                core_log "Обнаружена цель" "$id" "$tx $ty"
                send_to_kp "DETECTED" "$id" "$tx $ty"
            fi
        else
            # 2-я засечка → Классификация → Огонь (если ББ_БР)
            read -r x1 y1 mtime1 < "$state_file"
            rm -f "$state_file"
            touch "$DIR_UNIT/state/${id}.finished"

            dt=$(awk "BEGIN{d=$file_mtime-$mtime1; printf \"%.3f\", (d>0.01 ? d : 0.5)}")
            # Абстракция скорости (расстояние между засечками)
            dist=$(awk -v x1="$x1" -v y1="$y1" -v x2="$tx" -v y2="$ty" \
                'BEGIN { printf "%.0f", sqrt((x2-x1)**2 + (y2-y1)**2) }')
            speed=$(awk -v d="$dist" -v t="$dt" 'BEGIN{printf "%.0f", d/t}')

            if (( speed >= 8000 )); then type="ББ_БР"
            elif (( speed >= 250 )); then type="КР"
            elif (( speed >= 50 )); then type="САМОЛЁТ"
            else type="НЕИЗВ"; fi

             # Логируем классификацию ТОЛЬКО при первичном проходе
            if (( !is_reengaged )); then
                core_log "Классификация: $type (V=$speed м/с)" "$id" "$tx $ty"
                send_to_kp "CLASSIFIED" "$id" "$tx $ty" "TYPE=$type;V=$speed"
            fi

            # Логика уничтожения (только ББ_БР)
            if [[ "$type" == "ББ_БР" ]]; then
                ammo=$(cat "$AMMO_FILE" 2>/dev/null || echo 0)
                if (( ammo > 0 )); then
                    # Списываем ракету и запускаем выстрел
                    echo $((ammo - 1)) > "$AMMO_FILE"
                    mkdir -p /tmp/GenTargets/Destroy
                    echo "$COMP" > "/tmp/GenTargets/Destroy/$id"
                    
                    # Фиксируем время выстрела для таймаут-мониторинга
                    echo "$(date +%s)" > "$DIR_UNIT/state/${id}.shot"
                    
                    core_log "Выстрел произведён. Ожидание результата..." "$id" "$tx $ty"
                    send_to_kp "FIRE" "$id" "$tx $ty" "AMMO_LEFT=$((ammo-1))"
                else
                    core_log "Боекомплект отсутствует. Переход в режим обнаружения" "$id" "$tx $ty"
                    send_to_kp "NO_AMMO" "$id" "$tx $ty"
                fi
            fi
        fi
        mv "$file" "$DIR_UNIT/processed/" 2>/dev/null || rm -f "$file"
    done
    sleep 0.5
done

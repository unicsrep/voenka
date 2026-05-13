#!/usr/bin/env bash
set -uo pipefail

DIR_BASE="$(cd "$(dirname "$0")" && pwd)/../../.."
DIR_UNIT="$DIR_BASE/units/kp"
COMP="KP"
DB_FILE="$DIR_UNIT/db/vko.db"
MSG_DIR="$DIR_BASE/run/messages/kp"

source "$DIR_BASE/lib/unit_core.sh"
core_init "$COMP" "$DIR_UNIT" || exit 1
secret_init
mkdir -p "$MSG_DIR" "$DIR_UNIT/db"

# Инициализация БД (вывод PRAGMA скрыт)
sqlite3 "$DB_FILE" >/dev/null <<'SQL'
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT, time TEXT, src TEXT, type TEXT,
    target_id TEXT, coords TEXT, payload TEXT
);
CREATE TABLE IF NOT EXISTS units (
    name TEXT PRIMARY KEY, status TEXT DEFAULT 'OFFLINE', last_seen TEXT,
    ammo_curr INT DEFAULT 0, ammo_max INT DEFAULT 0
);
SQL

# Обработка входящих сообщений
process_messages() {
    [[ -d "$MSG_DIR" ]] || return
    local secret
    secret=$(<"$DIR_BASE/config/.secret_key" 2>/dev/null) || return
    
    for f in "$MSG_DIR"/*.msg; do
        [[ -f "$f" ]] || continue
        IFS='|' read -r ts src type target coords payload checksum < "$f" || continue
        
        # Проверка HMAC
        if [[ -n "$secret" ]]; then
            calc=$(printf '%s' "${ts}|${src}|${type}|${target}|${coords}|${payload}${secret}" | sha256sum | awk '{print $1}')
            if [[ "$calc" != "$checksum" ]]; then
                core_log "[!] НСД: подмена сообщения от $src"
                sqlite3 "$DB_FILE" "INSERT INTO events(time,src,type,target_id,coords,payload) VALUES('$ts','KP','NSD_ATTEMPT','','','src=$src');"
                rm -f "$f"; continue
            fi
        fi
        
        # Лог и БД
        echo "$ts $src $type id:$target $coords $payload" >> "$DIR_UNIT/logs/kp.log"
        sqlite3 "$DB_FILE" "INSERT INTO events(time,src,type,target_id,coords,payload) VALUES('$ts','$src','$type','$target','$coords','$payload');"
        
        # Обновление статуса и боезапаса юнита
        case "$type" in
            AMMO_STATUS|FIRE|RELOAD_CONFIRMED)
                local new_curr=0 new_max=""
                # Универсальный парсер боезапаса из payload
                if [[ "$payload" == *"AMMO_LEFT="* ]]; then
                    new_curr="${payload#*AMMO_LEFT=}"
                elif [[ "$payload" == *"COUNT="* ]]; then
                    new_curr="${payload#*COUNT=}"
                elif [[ "$payload" == *"CURRENT="* ]]; then
                    new_curr="${payload#*CURRENT=}"
                    new_curr="${new_curr%%/*}"
                    [[ "$payload" == *"MAX="* ]] && new_max="${payload#*MAX=}"
                fi
                new_curr=${new_curr:-0}
                
                local set_clause="status='ACTIVE', last_seen=datetime('now'), ammo_curr=$new_curr"
                [[ -n "$new_max" ]] && set_clause+=", ammo_max=$new_max"
                sqlite3 "$DB_FILE" "UPDATE units SET $set_clause WHERE name='$src';"
                ;;
            *)
                sqlite3 "$DB_FILE" "UPDATE units SET status='ACTIVE', last_seen=datetime('now') WHERE name='$src';"
                ;;
        esac
        rm -f "$f"
    done
}

# Проверка работоспособности
check_health() {
    for unit_dir in "$DIR_BASE"/units/*/; do
        local dir_name=$(basename "$unit_dir")
        [[ "$dir_name" == "kp" ]] && continue
        
        # 🔹 Нормализуем имя к ВЕРХНЕМУ регистру (как в COMP юнитов)
        local unit_name=$(echo "$dir_name" | tr '[:lower:]' '[:upper:]')
        
        # Файл блокировки ищем в нижнем регистре (так они создаются при старте)
        local lock="$DIR_BASE/run/${dir_name}.lock"
        
        if [[ -f "$lock" ]]; then
            # Безопасно извлекаем PID (устойчиво к WSL/пробелам)
            local pid=$(grep -oE '[0-9]+' "$lock" 2>/dev/null | head -1)
            if [[ -n "$pid" ]] && (( pid > 0 )) && kill -0 "$pid" 2>/dev/null; then
                sqlite3 "$DB_FILE" "UPDATE units SET status='ACTIVE', last_seen=datetime('now') WHERE name='$unit_name';"
            else
                sqlite3 "$DB_FILE" "UPDATE units SET status='OFFLINE', last_seen=datetime('now') WHERE name='$unit_name';"
            fi
        else
            sqlite3 "$DB_FILE" "INSERT OR REPLACE INTO units(name,status,last_seen) VALUES('$unit_name','OFFLINE',datetime('now'));"
        fi
    done
}

# CLI обработчик
handle_cmd() {
    local cmd="${1,,}" arg="$2"
    case "$cmd" in
        status|1)
            sqlite3 -header -column "$DB_FILE" "SELECT name, status, ammo_curr, ammo_max, last_seen FROM units ORDER BY name;"
            ;;
        reload|2)
            if [[ -z "$arg" ]]; then echo "Использование: reload <unit_name>"; return; fi
            local cmd_dir="$DIR_BASE/units/$arg/commands"
            if [[ -d "$cmd_dir" ]]; then
                echo "RELOAD" > "$cmd_dir/reload_$(date +%s)"
                echo "Команда RELOAD отправлена юниту $arg"
                core_log "Отправлена команда RELOAD -> $arg"
            else
                echo "Юнит '$arg' не найден"
            fi
            ;;
        stats|3)
            echo -e "\nОБЩАЯ СТАТИСТИКА"
            echo "Всего обнаружено: $(sqlite3 "$DB_FILE" "SELECT COUNT(*) FROM events WHERE type='DETECTED';")"
            echo "По юнитам:"
            sqlite3 "$DB_FILE" "SELECT src, COUNT(*) FROM events WHERE type='DETECTED' GROUP BY src;"
            echo "Всего уничтожено: $(sqlite3 "$DB_FILE" "SELECT COUNT(*) FROM events WHERE type='DESTROYED';")"
            echo "По юнитам:"
            sqlite3 "$DB_FILE" "SELECT src, COUNT(*) FROM events WHERE type='DESTROYED' GROUP BY src;"
            ;;
        exit|quit|4) return 1 ;;
        help)
            echo -e "\nДоступные команды:\n  status (1)  - Статус юнитов\n  reload <unit> (2) - Пополнить БК\n  stats (3)   - Статистика\n  exit (4)    - Выход"
            ;;
        *) echo "Неизвестная команда. Введите 'help'." ;;
    esac
    return 0
}

# Корректное завершение
trap 'core_log "КП остановлен"; exit 0' EXIT INT TERM

echo "КП ВКО запущен. Введите 'help' для списка команд."
health_tick=0

# Единый цикл
while true; do
    process_messages
    (( health_tick++ )) || true
    (( health_tick % 10 == 0 )) && check_health
    
    if read -t 0.5 -p "KP> " cmd arg 2>/dev/null; then
        [[ -z "$cmd" ]] && continue
        handle_cmd "$cmd" "$arg" || break
    fi
done

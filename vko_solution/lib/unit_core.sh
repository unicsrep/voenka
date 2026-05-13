#!/usr/bin/env bash
# unit_core.sh - Базовые функции для автономных юнитов ВКО
# Подключается через source в начале каждого скрипта юнита

SHARED_SECRET_FILE="$DIR_BASE/config/.secret_key"

core_init() {
    local comp="$1" dir_unit="$2"
    COMP="$comp"
    DIR_UNIT="$dir_unit"
    mkdir -p "$DIR_UNIT"/{inbox,processed,state,logs}
}

core_log() {
    local msg="$1" target="${2:-}" coords="${3:-}"
    local ts=$(date +"%d.%m %H:%M:%S:%3N")
    local log_file="$DIR_UNIT/logs/${COMP,,}.log"
    
    # Формат ТЗ: время элемент информация id_цели координаты
    local log_line="$ts $COMP $msg"
    [[ -n "$target" ]] && log_line+=" id:$target"
    [[ -n "$coords" ]] && log_line+=" $coords"

    echo "$log_line" >> "$log_file"
    
    # Ротация: храним ~5000 строк (~40 мин при 0.5с цикле)
    if [[ $(wc -l < "$log_file") -gt 5000 ]]; then
        tail -n 4000 "$log_file" > "${log_file}.tmp" && mv "${log_file}.tmp" "$log_file"
    fi
}

secret_init() {
    if [[ ! -f "$SHARED_SECRET_FILE" ]]; then
        # Генерируем криптографически стойкий ключ
        openssl rand -hex 32 > "$SHARED_SECRET_FILE" 2>/dev/null || \
        dd if=/dev/urandom bs=32 count=1 2>/dev/null | xxd -p > "$SHARED_SECRET_FILE"
        
        # Блокируем доступ для группы и остальных
        chmod 600 "$SHARED_SECRET_FILE"
        core_log "SEC" "[OK] Создан ключ HMAC: $(basename "$SHARED_SECRET_FILE")"
    else
        # Принудительно восстанавливаем права при каждом запуске
        if [[ "$(stat -c %a "$SHARED_SECRET_FILE" 2>/dev/null)" != "600" ]]; then
            chmod 600 "$SHARED_SECRET_FILE"
            core_log "SEC" "[WARN] Права на ключ восстановлены до 600"
        fi
    fi

    # Читаем ключ в память (только владелец имеет доступ благодаря chmod)
    SECRET=$(<"$SHARED_SECRET_FILE") || { core_log "SEC" "[ERR] Нет доступа к ключу"; exit 1; }
}

# Проверка направления к СПРО (скалярное произведение векторов)
core_check_direction_to_spro() {
    local x1=$1 y1=$2 x2=$3 y2=$4 spro_x=$5 spro_y=$6
    local vx=$((x2 - x1)) vy=$((y2 - y1))
    local tx=$((spro_x - x1)) ty=$((spro_y - y1))
    # Если V·T > 0, угол < 90° → цель движется в общем направлении к СПРО
    (( vx * tx + vy * ty > 0 ))
}

# Безопасное декодирование ID из имени файла
decode_target_id() {
    local name="$(basename "$1")" hex=""
    for ((i=2; i<${#name}; i+=4)); do hex="${hex}${name:$i:2}"; done
    printf '%s' "$(echo -n "$hex" | xxd -p -r 2>/dev/null | tr -cd '[:print:]')"
}

# Парсинг координат (устойчив к пробелам)
parse_target_coords() {
    awk '{ for(i=1;i<=NF;i++) { if($i=="X:") x=$(i+1); if($i=="Y:") y=$(i+1) }; print x, y }' "$1" 2>/dev/null
}

# Универсальная отправка сообщения на КП
send_to_kp() {
    local type="$1" target="${2:-}" coords="${3:-}" payload="${4:-}"
    local ts=$(date +"%d.%m %H:%M:%S:%3N")
    
    # Формат: время|отправитель|тип_события|id_цели|координаты|доп_данные|checksum
    local msg_body="${ts}|${COMP}|${type}|${target}|${coords}|${payload}"
    local checksum=$(echo -n "${msg_body}${SECRET}" | sha256sum | awk '{print $1}')
    local full_msg="${msg_body}|${checksum}"

    # Атомарная запись в очередь КП (защита от race-condition)
    local msg_dir="$DIR_BASE/run/messages/kp"
    mkdir -p "$msg_dir" 2>/dev/null || true
    local tmp_file
    tmp_file=$(mktemp -p "$msg_dir" ".XXXXXX.tmp" 2>/dev/null) || return 1
    
    echo "$full_msg" > "$tmp_file"
    mv "$tmp_file" "$msg_dir/${COMP}_${target:-system}_$$.msg"
}

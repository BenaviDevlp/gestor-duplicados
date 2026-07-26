#!/usr/bin/env bash
set -Eeuo pipefail

PROGRAM=${0##*/}
TEMP_DIR=""
umask 077

cleanup() {
    local status=$?
    if [[ -n $TEMP_DIR && -d $TEMP_DIR ]]; then
        rm -rf -- "$TEMP_DIR"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

usage() {
    cat <<'EOF'
Uso:
  gestor-duplicados.sh scan DIRECTORIO [--report ARCHIVO]
  gestor-duplicados.sh quarantine DIRECTORIO [opciones]
  gestor-duplicados.sh restore SESION [opciones]

Opciones de quarantine:
  --quarantine-dir DIR   Raíz de cuarentena (predeterminado: directorio local del usuario).
  --report ARCHIVO       Copia el reporte legible en ARCHIVO.
  --apply                Habilita movimientos; sin esta opción solo simula.
  --yes                  Omite la confirmación interactiva (requiere --apply).

Opciones de restore:
  --apply                Habilita la restauración; sin esta opción solo simula.
  --yes                  Omite la confirmación interactiva (requiere --apply).

Nunca se elimina contenido. La cuarentena conserva exactamente el primer
archivo encontrado de cada grupo SHA-256+tamaño y mueve solo las copias. Los
manifiestos internos usan campos terminados en NUL para admitir espacios,
tabuladores y saltos de línea en nombres de archivo.
EOF
}

error() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'AVISO: %s\n' "$*" >&2; }
require_value() { [[ $# -ge 2 && -n ${2:-} ]] || error "Falta el valor de $1"; }

require_dependencies() {
    local command_name
    for command_name in find sha256sum stat realpath mktemp mkdir mv cp; do
        command -v "$command_name" >/dev/null 2>&1 || error "Dependencia ausente: $command_name"
    done
}

prepare_temp() {
    [[ -n $TEMP_DIR ]] && return
    TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/gestor-duplicados.XXXXXXXX") || error "No se pudo crear el temporal"
}

canonical_existing_dir() {
    [[ -d $1 ]] || error "No existe el directorio: $1"
    realpath -e -- "$1"
}

validate_report_path() {
    [[ -z $1 ]] && return
    [[ -d $(dirname -- "$1") ]] || error "No existe el directorio del reporte: $(dirname -- "$1")"
}

# Crea grupos en archivos NUL. No concatena rutas con delimitadores de texto.
build_inventory() {
    local target=$1 report=$2 file size hash_line hash key gid count path escaped first
    local body="$TEMP_DIR/report-body.txt"
    GROUP_DIR="$TEMP_DIR/groups"
    mkdir -p -- "$GROUP_DIR"

    declare -gA GROUP_BY_KEY=()
    declare -gA GROUP_COUNT=()
    declare -gA GROUP_HASH=()
    declare -gA GROUP_SIZE=()
    TOTAL_FILES=0
    TOTAL_KEYS=0
    DUPLICATE_GROUPS=0
    DUPLICATE_FILES=0

    while IFS= read -r -d '' file; do
        ((TOTAL_FILES += 1))
        if ! size=$(stat -c %s -- "$file" 2>/dev/null); then
            warn "No se pudo leer el tamaño; se omite: $(printf '%q' "$file")"
            continue
        fi
        if ! hash_line=$(sha256sum -- "$file" 2>/dev/null); then
            warn "No se pudo calcular SHA-256; se omite: $(printf '%q' "$file")"
            continue
        fi
        hash_line=${hash_line#\\}
        hash=${hash_line:0:64}
        if [[ ! $hash =~ ^[[:xdigit:]]{64}$ ]]; then
            warn "Salida SHA-256 inesperada; se omite: $(printf '%q' "$file")"
            continue
        fi
        key="$size:$hash"
        if [[ -z ${GROUP_BY_KEY[$key]+present} ]]; then
            ((TOTAL_KEYS += 1))
            gid=$TOTAL_KEYS
            GROUP_BY_KEY[$key]=$gid
            GROUP_COUNT[$gid]=0
            GROUP_HASH[$gid]=${hash,,}
            GROUP_SIZE[$gid]=$size
        else
            gid=${GROUP_BY_KEY[$key]}
        fi
        ((GROUP_COUNT[$gid] += 1))
        printf '%s\0' "$file" >> "$GROUP_DIR/$gid.paths0"
    done < <(find "$target" -type f -print0)

    for ((gid = 1; gid <= TOTAL_KEYS; gid++)); do
        count=${GROUP_COUNT[$gid]}
        if ((count > 1)); then
            ((DUPLICATE_GROUPS += 1))
            ((DUPLICATE_FILES += count - 1))
        fi
    done

    : > "$body"
    for ((gid = 1; gid <= TOTAL_KEYS; gid++)); do
        count=${GROUP_COUNT[$gid]}
        ((count > 1)) || continue
        printf '\nGRUPO %d | sha256=%s | bytes=%s | archivos=%d\n' \
            "$gid" "${GROUP_HASH[$gid]}" "${GROUP_SIZE[$gid]}" "$count" >> "$body"
        first=true
        while IFS= read -r -d '' path; do
            printf -v escaped '%q' "$path"
            if [[ $first == true ]]; then
                printf '  ORIGINAL  %s\n' "$escaped" >> "$body"
                first=false
            else
                printf '  COPIA     %s\n' "$escaped" >> "$body"
            fi
        done < "$GROUP_DIR/$gid.paths0"
    done

    {
        printf 'REPORTE DE DUPLICADOS\n'
        printf 'Directorio: %q\n' "$target"
        printf 'Archivos examinados: %d\n' "$TOTAL_FILES"
        printf 'Grupos duplicados: %d\n' "$DUPLICATE_GROUPS"
        printf 'Copias que pueden ponerse en cuarentena: %d\n' "$DUPLICATE_FILES"
        cat -- "$body"
    } > "$report"
}

verify_inventory_unchanged() {
    local gid count path size hash_line hash expected
    for ((gid = 1; gid <= TOTAL_KEYS; gid++)); do
        count=${GROUP_COUNT[$gid]}
        ((count > 1)) || continue
        expected="${GROUP_SIZE[$gid]}:${GROUP_HASH[$gid]}"
        while IFS= read -r -d '' path; do
            [[ -f $path ]] || error "Un archivo cambió o desapareció tras el análisis: $(printf '%q' "$path")"
            size=$(stat -c %s -- "$path" 2>/dev/null) \
                || error "No se pudo volver a leer: $(printf '%q' "$path")"
            hash_line=$(sha256sum -- "$path" 2>/dev/null) \
                || error "No se pudo volver a verificar: $(printf '%q' "$path")"
            hash_line=${hash_line#\\}
            hash=${hash_line:0:64}
            [[ "$size:${hash,,}" == "$expected" ]] \
                || error "Un archivo cambió tras el análisis; no se movió nada: $(printf '%q' "$path")"
        done < "$GROUP_DIR/$gid.paths0"
    done
}

copy_or_print_report() {
    local generated=$1 requested=$2
    cat -- "$generated"
    if [[ -n $requested ]]; then
        cp -- "$generated" "$requested"
        printf 'Reporte guardado en: %s\n' "$requested" >&2
    fi
}

confirm_action() {
    local expected=$1 prompt=$2 answer
    printf '%s\nEscriba %s para continuar: ' "$prompt" "$expected" >/dev/tty 2>/dev/null \
        || error "No hay terminal para confirmar; revise el plan y use --yes si procede"
    IFS= read -r answer </dev/tty \
        || error "No se pudo leer la confirmación"
    [[ $answer == "$expected" ]] || error "Operación cancelada"
}

scan_command() {
    local target_input=${1:-} report_requested=$2 target generated
    [[ -n $target_input ]] || error "scan requiere DIRECTORIO"
    target=$(canonical_existing_dir "$target_input")
    validate_report_path "$report_requested"
    prepare_temp
    generated="$TEMP_DIR/scan-report.txt"
    build_inventory "$target" "$generated"
    copy_or_print_report "$generated" "$report_requested"
}

quarantine_command() {
    local target_input=$1 quarantine_input=$2 report_requested=$3 apply=$4 assume_yes=$5
    local target quarantine_root generated session manifest gid count first path relative destination moved
    [[ -n $target_input ]] || error "quarantine requiere DIRECTORIO"
    target=$(canonical_existing_dir "$target_input")
    quarantine_root=$(realpath -m -- "$quarantine_input")
    validate_report_path "$report_requested"

    case "$quarantine_root/" in
        "$target/"*) error "La cuarentena debe estar fuera del directorio analizado" ;;
    esac

    prepare_temp
    generated="$TEMP_DIR/quarantine-report.txt"
    build_inventory "$target" "$generated"
    copy_or_print_report "$generated" "$report_requested"

    if ((DUPLICATE_FILES == 0)); then
        printf 'No hay copias para poner en cuarentena.\n'
        return 0
    fi
    if [[ $apply != true ]]; then
        printf '\nSIMULACIÓN: se conservará un original por grupo y se moverán %d copias.\n' "$DUPLICATE_FILES"
        printf 'Destino raíz previsto: %s\nUse --apply para habilitar movimientos.\n' "$quarantine_root"
        return 0
    fi
    if [[ $assume_yes != true ]]; then
        confirm_action MOVER "Se moverán $DUPLICATE_FILES copias a una cuarentena restaurable."
    fi
    # Reduce el riesgo de actuar sobre un inventario obsoleto antes del primer movimiento.
    verify_inventory_unchanged

    mkdir -p -- "$quarantine_root"
    session="$quarantine_root/session-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    mkdir -p -- "$session/files"
    manifest="$session/manifest.nul"
    : > "$manifest"
    printf '%s\0' "$target" > "$session/source-root.nul"
    cp -- "$generated" "$session/report.txt"
    printf 'INCOMPLETE\n' > "$session/status"

    moved=0
    for ((gid = 1; gid <= TOTAL_KEYS; gid++)); do
        count=${GROUP_COUNT[$gid]}
        ((count > 1)) || continue
        first=true
        while IFS= read -r -d '' path; do
            if [[ $first == true ]]; then
                first=false
                continue
            fi
            relative=$(realpath --relative-to="$target" -- "$path")
            [[ $relative != ../* && $relative != .. ]] || error "Ruta fuera del alcance detectada"
            destination="$session/files/$relative"
            mkdir -p -- "$(dirname -- "$destination")"
            # Se registra antes de mover: una interrupción deja un plan auditable.
            printf '%s\0%s\0' "$path" "$destination" >> "$manifest"
            if mv -- "$path" "$destination"; then
                ((moved += 1))
            else
                warn "Falló el movimiento de: $(printf '%q' "$path")"
                warn "La sesión parcial puede restaurarse: $session"
                return 1
            fi
        done < "$GROUP_DIR/$gid.paths0"
    done

    printf 'COMPLETE\n' > "$session/status"
    printf 'Cuarentena completada: %d copias movidas.\nSesión restaurable: %s\n' "$moved" "$session"
}

restore_command() {
    local session_input=$1 apply=$2 assume_yes=$3
    local session manifest source_root_file source_root files_root source stored escaped
    local resolved_source resolved_stored relative expected count conflicts restored
    [[ -n $session_input ]] || error "restore requiere SESION"
    session=$(canonical_existing_dir "$session_input")
    manifest="$session/manifest.nul"
    source_root_file="$session/source-root.nul"
    [[ -f $manifest && ! -L $manifest ]] || error "La sesión no contiene un manifest.nul regular"
    [[ -f $source_root_file && ! -L $source_root_file ]] \
        || error "La sesión no contiene un source-root.nul regular"
    [[ -d $session/files && ! -L $session/files ]] || error "La sesión no contiene files/ válido"

    exec 3< "$source_root_file"
    IFS= read -r -d '' source_root <&3 || error "source-root.nul no contiene una raíz NUL válida"
    if IFS= read -r -n 1 _extra <&3; then
        error "source-root.nul contiene datos adicionales"
    fi
    exec 3<&-
    source_root=$(canonical_existing_dir "$source_root")
    files_root=$(canonical_existing_dir "$session/files")

    count=0
    printf 'PLAN DE RESTAURACIÓN\nSesión: %s\nRaíz confinada: %s\n' "$session" "$source_root"
    exec 3< "$manifest"
    while true; do
        source=""
        if ! IFS= read -r -d '' source <&3; then
            [[ -z $source ]] || error "manifest.nul termina con un registro incompleto"
            break
        fi
        stored=""
        IFS= read -r -d '' stored <&3 || error "manifest.nul termina con un registro incompleto"
        [[ -n $source && -n $stored ]] || error "manifest.nul contiene una ruta vacía"

        resolved_source=$(realpath -m -- "$source")
        case "$resolved_source/" in
            "$source_root/"*) ;;
            *) error "El manifiesto intenta restaurar fuera de la raíz original" ;;
        esac
        [[ -e $stored || -L $stored ]] || continue
        [[ -f $stored && ! -L $stored ]] || error "La copia en cuarentena no es un archivo regular"
        resolved_stored=$(realpath -e -- "$stored")
        case "$resolved_stored/" in
            "$files_root/"*) ;;
            *) error "El manifiesto referencia contenido fuera de la sesión" ;;
        esac
        relative=$(realpath --relative-to="$source_root" -- "$resolved_source")
        expected=$(realpath -m -- "$files_root/$relative")
        [[ $resolved_stored == "$expected" ]] \
            || error "El origen y la copia del manifiesto no corresponden"

        printf -v escaped '%q' "$resolved_source"
        printf '  RESTAURAR %s\n' "$escaped"
        ((count += 1))
    done
    exec 3<&-
    printf 'Archivos disponibles para restaurar: %d\n' "$count"

    ((count > 0)) || return 0
    if [[ $apply != true ]]; then
        printf 'SIMULACIÓN: no se movió ningún archivo. Use --apply para restaurar.\n'
        return 0
    fi
    if [[ $assume_yes != true ]]; then
        confirm_action RESTAURAR "Se restaurarán $count archivos sin sobrescribir destinos existentes."
    fi

    restored=0
    conflicts=0
    exec 3< "$manifest"
    while true; do
        source=""
        if ! IFS= read -r -d '' source <&3; then
            [[ -z $source ]] || error "manifest.nul cambió y termina con un registro incompleto"
            break
        fi
        stored=""
        IFS= read -r -d '' stored <&3 || error "manifest.nul cambió y termina con un registro incompleto"
        resolved_source=$(realpath -m -- "$source")
        case "$resolved_source/" in
            "$source_root/"*) ;;
            *) error "El manifiesto cambió e intenta salir de la raíz original" ;;
        esac
        [[ -e $stored || -L $stored ]] || continue
        [[ -f $stored && ! -L $stored ]] || error "La copia en cuarentena dejó de ser regular"
        resolved_stored=$(realpath -e -- "$stored")
        case "$resolved_stored/" in
            "$files_root/"*) ;;
            *) error "El manifiesto cambió y referencia contenido externo" ;;
        esac
        relative=$(realpath --relative-to="$source_root" -- "$resolved_source")
        expected=$(realpath -m -- "$files_root/$relative")
        [[ $resolved_stored == "$expected" ]] || error "El manifiesto cambió durante la restauración"

        if [[ -e $resolved_source || -L $resolved_source ]]; then
            warn "Conflicto; no se sobrescribe: $(printf '%q' "$resolved_source")"
            ((conflicts += 1))
            continue
        fi
        mkdir -p -- "$(dirname -- "$resolved_source")"
        if mv -- "$resolved_stored" "$resolved_source"; then
            ((restored += 1))
        else
            warn "No se pudo restaurar: $(printf '%q' "$resolved_source")"
            ((conflicts += 1))
        fi
    done
    exec 3<&-

    if ((conflicts == 0)); then
        printf 'RESTORED\n' > "$session/status"
    fi
    printf 'Restaurados: %d | Conflictos/errores: %d\n' "$restored" "$conflicts"
    ((conflicts == 0))
}

COMMAND=${1:-}
[[ -n $COMMAND ]] || { usage; exit 1; }
shift || true

REPORT_REQUESTED=""
QUARANTINE_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/gestor-duplicados/quarantine"
QUARANTINE_DIR_SET=false
APPLY=false
ASSUME_YES=false
TARGET=""

case $COMMAND in
    -h|--help) usage; exit 0 ;;
    scan|quarantine|restore)
        [[ $# -gt 0 ]] || error "$COMMAND requiere una ruta"
        TARGET=$1
        shift
        ;;
    *) error "Comando desconocido: $COMMAND" ;;
esac

while (($#)); do
    case $1 in
        --report) require_value "$@"; REPORT_REQUESTED=$2; shift 2 ;;
        --quarantine-dir) require_value "$@"; QUARANTINE_DIR=$2; QUARANTINE_DIR_SET=true; shift 2 ;;
        --apply) APPLY=true; shift ;;
        --yes) ASSUME_YES=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) error "Opción desconocida: $1" ;;
    esac
done

[[ $ASSUME_YES != true || $APPLY == true ]] || error "--yes solo es válido junto con --apply"
case $COMMAND in
    scan)
        [[ $APPLY == false && $ASSUME_YES == false ]] || error "--apply/--yes no son válidos para scan"
        [[ $QUARANTINE_DIR_SET == false ]] || error "--quarantine-dir no es válido para scan"
        ;;
    quarantine) ;;
    restore)
        [[ -z $REPORT_REQUESTED ]] || error "--report no es válido para restore"
        [[ $QUARANTINE_DIR_SET == false ]] || error "--quarantine-dir no es válido para restore"
        ;;
esac

require_dependencies
case $COMMAND in
    scan) scan_command "$TARGET" "$REPORT_REQUESTED" ;;
    quarantine) quarantine_command "$TARGET" "$QUARANTINE_DIR" "$REPORT_REQUESTED" "$APPLY" "$ASSUME_YES" ;;
    restore) restore_command "$TARGET" "$APPLY" "$ASSUME_YES" ;;
esac

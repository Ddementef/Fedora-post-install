#!/usr/bin/env bash
# Настройка мультимедиа, обновление и диагностика Fedora.
# Запуск от обычного пользователя: ./fedora-post-install.sh --help

set -uo pipefail

usage() {
    cat <<'HELP'
Использование: ./fedora-post-install.sh [параметры]

Режимы (по умолчанию recommended):
  --mode basic        Обновление системы, RPM Fusion Free, кодеки
  --mode recommended  Базовый режим + аппаратное ускорение видео
  --mode full         Рекомендуемый + дополнительные кодеки, Flatpak, прошивки
  --mode diagnose     Только сведения о системе и тесты мультимедиа
  --mode selective    Интерактивный выбор этапов
  --basic, --recommended, --full, --diagnose, --selective
                     Краткие имена режимов

Параметры:
  --dry-run          Показать план без sudo, загрузок и установки
  -y, --yes          Подтвердить обычные операции установки (без запросов DNF)
  --nonfree          Подключить RPM Fusion Nonfree
  --nvidia           Разрешить установку подходящего драйвера NVIDIA
  --nvidia-driver ИМЯ  Явно выбрать akmod-nvidia, akmod-nvidia-580xx,
                       akmod-nvidia-470xx или akmod-nvidia-390xx
  --firmware         Проверить и разрешить установку обновлений прошивок
  --check-firmware   Только проверить наличие обновлений прошивок
  --flatpak          Обновить установленные приложения и среды Flatpak
  --skip-cisco       Временно исключить Cisco OpenH264 из транзакций DNF
  --no-tests         Пропустить тесты кодирования, декодирования и VA-API
  -h, --help         Показать справку

В интерактивном режиме установка NVIDIA и прошивок запрашивается отдельно.
Для автоматического запуска этих этапов нужны явные --nvidia/--firmware.
На Atomic Desktops (rpm-ostree) изменения применяются после перезагрузки;
при первом подключении репозиториев повторите запуск после перезагрузки.
HELP
}

MODE=recommended
DRY_RUN=0
ASSUME_YES=0
WANT_NONFREE=0
NVIDIA_REQUEST=0
NVIDIA_OVERRIDE=""
FIRMWARE_REQUEST=none
FLATPAK_REQUEST=0
SKIP_CISCO=0
NO_TESTS=0

while (( $# )); do
    case "$1" in
        --mode)
            if (( $# < 2 )); then echo "Укажите режим после --mode" >&2; exit 2; fi
            MODE="$2"; shift ;;
        --mode=*) MODE="${1#*=}" ;;
        --basic|--recommended|--full|--diagnose|--selective) MODE="${1#--}" ;;
        --dry-run) DRY_RUN=1 ;;
        -y|--yes) ASSUME_YES=1 ;;
        --nonfree) WANT_NONFREE=1 ;;
        --nvidia) NVIDIA_REQUEST=1 ;;
        --nvidia-driver)
            if (( $# < 2 )); then echo "Укажите имя пакета драйвера" >&2; exit 2; fi
            NVIDIA_OVERRIDE="$2"; NVIDIA_REQUEST=1; shift ;;
        --firmware) FIRMWARE_REQUEST=install ;;
        --check-firmware) FIRMWARE_REQUEST=check ;;
        --flatpak) FLATPAK_REQUEST=1 ;;
        --skip-cisco) SKIP_CISCO=1 ;;
        --no-tests) NO_TESTS=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Неизвестный параметр: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done
case "$MODE" in basic|recommended|full|diagnose|selective) ;; *) echo "Неизвестный режим: $MODE" >&2; exit 2 ;; esac
case "$NVIDIA_OVERRIDE" in ''|akmod-nvidia|akmod-nvidia-580xx|akmod-nvidia-470xx|akmod-nvidia-390xx) ;;
    *) echo "Неизвестная ветка NVIDIA: $NVIDIA_OVERRIDE" >&2; exit 2 ;;
esac

if [[ "$MODE" == diagnose ]] && { (( WANT_NONFREE || NVIDIA_REQUEST || FLATPAK_REQUEST )) || [[ "$FIRMWARE_REQUEST" == install ]]; }; then
    echo "Режим diagnose допускает только диагностику и --check-firmware." >&2
    exit 2
fi
if (( EUID == 0 )); then
    echo "Запустите скрипт от обычного пользователя. Права sudo запрашиваются по необходимости." >&2
    exit 1
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)" || exit 1
LOG_FILE="$(mktemp "${SCRIPT_DIR}/fedora-post-install-$(date +%Y%m%d-%H%M%S)-XXXXXX.log")" || exit 1
WORK_DIR="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$WORK_DIR"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
LAST_OUTPUT="$WORK_DIR/last-command.log"
SUMMARY=()
ISSUES=0
REBOOT=0
ATOMIC_WAIT=0
ATOMIC_CHANGED=0

log() { printf '%s\n' "$*" | tee -a "$LOG_FILE"; }
record() {
    local status="$1" label="$2" detail="${3:-}"
    local line="[$status] $label${detail:+ — $detail}"
    SUMMARY+=("$line")
    log "$line"
    case "$status" in ОШИБКА|ЧАСТИЧНО) ISSUES=1 ;; esac
}

command_line() {
    printf -v COMMAND_TEXT '%q ' "$@"
    log "+ ${COMMAND_TEXT% }"
}
run() {
    command_line "$@"
    : > "$LAST_OUTPUT"
    "$@" 2>&1 | tee -a "$LOG_FILE" "$LAST_OUTPUT"
    return $?
}
change() {
    if (( DRY_RUN )); then command_line "$@"; return 0; fi
    run "$@"
}
has() { command -v "$1" >/dev/null 2>&1; }
installed() {
    local package="$1"
    case "$package" in
        *."$ARCH"|*.i686|*.noarch) rpm -q --quiet "$package" 2>/dev/null ;;
        *) rpm -q --quiet "$package.$ARCH" 2>/dev/null || rpm -q --quiet "$package.noarch" 2>/dev/null ;;
    esac
}
ask() {
    local answer
    [[ -t 0 ]] || return 1
    read -rp "$1 [y/N] " answer || return 1
    [[ "$answer" =~ ^([Yy]|[Yy][Ee][Ss]|[Дд]|[Дд][Аа])$ ]]
}

finish() {
    log ""
    log "========== Итоги =========="
    local line
    for line in "${SUMMARY[@]}"; do log "  $line"; done
    if (( REBOOT )); then log "Для применения изменений требуется перезагрузка. После неё запустите --diagnose или повторите выбранный режим."; fi
    if (( DRY_RUN )); then log "Это предварительный план. Доступность пакетов и зависимости проверяются при установке."; fi
    log "Лог: $LOG_FILE"
}

# Определяем тип ОС до выполнения любых транзакций.
if [[ ! -r /etc/os-release ]]; then log "Не удалось определить ОС."; exit 1; fi
# shellcheck source=/dev/null
. /etc/os-release
if [[ "${ID:-}" != fedora ]]; then log "Поддерживается Fedora Linux. Обнаружено: ${PRETTY_NAME:-неизвестно}"; exit 1; fi
if ! has rpm; then log "Не найдена команда rpm."; exit 1; fi
FEDORA_VERSION="$(rpm -E %fedora)"
ARCH="$(rpm -E '%{_arch}')"
if [[ ! "$FEDORA_VERSION" =~ ^[0-9]+$ ]]; then log "Не удалось определить номер выпуска Fedora."; exit 1; fi
BACKEND=dnf5
if [[ -e /run/ostree-booted ]]; then
    if has rpm-ostree; then BACKEND=ostree; else BACKEND=bootc; fi
fi
if [[ "$BACKEND" == dnf5 ]] && ! has dnf5 && [[ "$MODE" != diagnose ]]; then
    log "Для установки на обычной Fedora необходим DNF5."; exit 1
fi
if [[ "$BACKEND" == bootc ]] && [[ "$MODE" != diagnose ]]; then
    log "Обнаружена образная система без rpm-ostree. Для неё доступен режим --diagnose; пакеты следует добавлять в образ системы."
    exit 1
fi
if [[ -n "${SUPPORT_END:-}" && "${SUPPORT_END}" < "$(date +%F)" ]]; then log "[!] Срок поддержки этого выпуска Fedora истёк. Доступность репозиториев может быть ограничена."; fi

# Используем класс PCI (03xx), поэтому аудиоустройства GPU не принимаются за видеокарты.
GPU_LINES=()
if has lspci; then
    mapfile -t GPU_LINES < <(LC_ALL=C lspci -Dnn | awk '/\[03[0-9a-fA-F][0-9a-fA-F]\]/')
fi
if (( ! ${#GPU_LINES[@]} )); then
    for pci in /sys/bus/pci/devices/*; do
        [[ -r "$pci/class" && -r "$pci/vendor" && -r "$pci/device" ]] || continue
        read -r pci_class < "$pci/class"
        [[ "$pci_class" == 0x03* ]] || continue
        read -r pci_vendor < "$pci/vendor"
        read -r pci_device < "$pci/device"
        GPU_LINES+=("${pci##*/} [${pci_class:2:4}]: [${pci_vendor#0x}:${pci_device#0x}]")
    done
fi
HAS_AMD=0
HAS_INTEL=0
HAS_NVIDIA=0
INTEL_LEGACY=0
INTEL_MODERN=0
NVIDIA_MODELS=()
for gpu in "${GPU_LINES[@]}"; do
    case "$gpu" in
        *'[1002:'*) HAS_AMD=1 ;;
        *'[8086:'*)
            HAS_INTEL=1
            case "${gpu,,}" in
                *haswell*|*"ivy bridge"*|*"sandy bridge"*|*"bay trail"*|*valleyview*|*ironlake*|*clarkdale*|*arrandale*|*gma*|*"4 series"*|*'8086:01'*|*'8086:04'*|*'8086:0a'*|*'8086:0d'*|*'8086:0f3'*) INTEL_LEGACY=1 ;;
                *broadwell*|*skylake*|*"lake"*|*apollo*|*gemini*|*arc*|*'8086:16'*|*'8086:19'*|*'8086:3e'*|*'8086:59'*|*'8086:46'*|*'8086:56'*) INTEL_MODERN=1 ;;
                *) INTEL_MODERN=1; INTEL_LEGACY=1 ;; # Неизвестный PCI ID: разные VA-API библиотеки могут сосуществовать.
            esac ;;
        *'[10de:'*|*'[10DE:'*) HAS_NVIDIA=1; NVIDIA_MODELS+=("$gpu") ;;
    esac
done
SECURE_BOOT=unknown
if [[ ! -d /sys/firmware/efi ]]; then
    SECURE_BOOT=disabled
elif has mokutil; then
    sb_info="$(LC_ALL=C mokutil --sb-state 2>&1)"
    case "$sb_info" in *'SecureBoot enabled'*) SECURE_BOOT=enabled ;; *'SecureBoot disabled'*) SECURE_BOOT=disabled ;; esac
fi
NVIDIA_INSTALLED=""
for branch in akmod-nvidia akmod-nvidia-open akmod-nvidia-580xx akmod-nvidia-470xx akmod-nvidia-390xx; do
    if installed "$branch"; then NVIDIA_INSTALLED="$branch"; break; fi
done

log "${PRETTY_NAME:-Fedora $FEDORA_VERSION} | архитектура: $ARCH | менеджер: $BACKEND"
log "Ядро: $(uname -r) | сессия: ${XDG_SESSION_TYPE:-не определена} | Secure Boot: $SECURE_BOOT"
log "Видеокарты:"
if (( ${#GPU_LINES[@]} )); then for gpu in "${GPU_LINES[@]}"; do log "  $gpu"; done; else log "  PCI-видеокарты не обнаружены (возможна виртуальная или ARM-система)."; fi
log "Режим: $MODE"

UPDATE=0; CODECS=0; ACCEL=0; EXTRAS=0; FLATPAK=0; FIRMWARE=none; TESTS=1
case "$MODE" in
    basic) UPDATE=1; CODECS=1 ;;
    recommended) UPDATE=1; CODECS=1; ACCEL=1 ;;
    full) UPDATE=1; CODECS=1; ACCEL=1; EXTRAS=1; FLATPAK=1; FIRMWARE=offer ;;
    selective)
        if [[ ! -t 0 ]]; then log "Выборочный режим требует интерактивного терминала."; exit 2; fi
        ask "Обновить систему?" && UPDATE=1
        ask "Установить основные кодеки?" && CODECS=1
        ask "Настроить аппаратное ускорение?" && ACCEL=1
        ask "Добавить дополнительные мультимедийные компоненты?" && EXTRAS=1
        ask "Обновить приложения Flatpak?" && FLATPAK=1
        ask "Проверить обновления прошивок?" && FIRMWARE=offer
        ask "Провести мультимедийные тесты?" || TESTS=0 ;;
    diagnose) ;;
esac
(( FLATPAK_REQUEST )) && FLATPAK=1
[[ "$FIRMWARE_REQUEST" != none ]] && FIRMWARE="$FIRMWARE_REQUEST"
(( NO_TESTS )) && TESTS=0
if (( HAS_NVIDIA && ACCEL )) && [[ -z "$NVIDIA_INSTALLED" && ! -d /sys/module/nvidia ]] && (( ! NVIDIA_REQUEST && ! ASSUME_YES && ! DRY_RUN )); then
    ask "Установить драйвер NVIDIA (если найден совместимый пакет)?" && NVIDIA_REQUEST=1
fi
if (( NVIDIA_REQUEST )); then
    ACCEL=1
    (( HAS_NVIDIA )) && WANT_NONFREE=1
fi
if (( ACCEL && HAS_INTEL && INTEL_MODERN )); then WANT_NONFREE=1; fi
NEED_FREE=0
if (( CODECS || EXTRAS || WANT_NONFREE || (ACCEL && (HAS_AMD || HAS_INTEL || HAS_NVIDIA)) )); then NEED_FREE=1; fi

log "Выбрано — обновление: $UPDATE, кодеки: $CODECS, GPU: $ACCEL, дополнительные: $EXTRAS, Flatpak: $FLATPAK, прошивки: $FIRMWARE, тесты: $TESTS."
if [[ "$MODE" != diagnose ]] && (( ! DRY_RUN && ! ASSUME_YES )); then
    if [[ ! -t 0 ]]; then log "Для запуска без терминала используйте --yes или --dry-run."; exit 2; fi
    if ! ask "Применить выбранные этапы настройки?"; then log "Отменено пользователем."; exit 0; fi
fi
# Защищаем повторный параллельный запуск этого же файла; менеджеры пакетов
# дополнительно используют собственные блокировки транзакций.
if [[ "$MODE" != diagnose ]] && (( ! DRY_RUN )) && has flock; then
    if ! exec {INSTALL_LOCK}<"${BASH_SOURCE[0]}" || ! flock -n "$INSTALL_LOCK"; then
        log "[!] Уже выполняется другой экземпляр скрипта."
        exit 1
    fi
fi

DNF_YES=()
(( ASSUME_YES )) && DNF_YES=(--assumeyes)
REPO_LIST=""
refresh_repo_list() {
    REPO_LIST="$(LC_ALL=C dnf5 --setopt="logdir=$WORK_DIR" repo list --all 2>>"$LOG_FILE")"
}
repo_status() { awk -v id="$1" '$1 == id {print $NF; exit}' <<< "$REPO_LIST"; }
if [[ "$BACKEND" == dnf5 ]] && has dnf5; then
    refresh_repo_list || log "[!] Не удалось прочитать список репозиториев."
fi
if (( SKIP_CISCO )) && [[ -z "$(repo_status fedora-cisco-openh264)" ]]; then
    SKIP_CISCO=0
fi
if (( SKIP_CISCO )); then record ПРОПУСК "Cisco OpenH264" "временно исключён из транзакций по запросу"; fi

# Временный обход Cisco применяется только к командам этого запуска.
dnf_call() {
    local -a options=()
    (( SKIP_CISCO )) && options+=(--disable-repo=fedora-cisco-openh264)
    if change sudo env LC_ALL=C dnf5 "${options[@]}" "$@"; then return 0; fi
    if (( ! SKIP_CISCO )) && [[ "$(repo_status fedora-cisco-openh264)" == enabled ]] &&
        grep -Ei '(error|fail|cannot|could not|status code|all mirrors)' "$LAST_OUTPUT" | grep -Ei '(cisco|openh264)' >/dev/null; then
        log "[!] Ошибка загрузки Cisco OpenH264. Повторяем транзакцию с временным исключением репозитория."
        SKIP_CISCO=1
        record ЧАСТИЧНО "Cisco OpenH264" "исключён из текущих транзакций; конфигурация репозитория сохранена"
        change sudo env LC_ALL=C dnf5 --disable-repo=fedora-cisco-openh264 "$@"
        return $?
    fi
    return 1
}
dnf_tx() { dnf_call "${DNF_YES[@]}" "$@"; }

# Для репозиториев и недостающих пакетов фиксируем реальный статус, включая отложенные изменения Atomic.
package_change_result() {
    local label="$1"; shift
    if (( DRY_RUN )); then record ПЛАН "$label"; return; fi
    if [[ "$BACKEND" == ostree ]]; then
        ATOMIC_CHANGED=1; REBOOT=1
        record ПЕРЕЗАГРУЗКА "$label" "изменения подготовлены в новом deployment"
        return
    fi
    local package
    for package in "$@"; do
        if ! installed "$package"; then record ЧАСТИЧНО "$label" "не найден установленный пакет $package"; return 1; fi
    done
    record ГОТОВО "$label"
}

# Проверяем точное имя и архитектуру до установки; при недоступности одного
# пакета устанавливаем остальные и явно отмечаем неполный результат.
install_packages() {
    local label="$1"; shift
    local -a missing=() available=() unavailable=()
    local -a options=()
    if [[ "${1:-}" == --no-downgrade ]]; then
        options+=(--setopt=allow_downgrade=False)
        shift
    fi
    local package name candidate
    for package in "$@"; do
        installed "$package" || missing+=("$package")
    done
    if (( ! ${#missing[@]} )); then record УЖЕ "$label" "пакеты установлены"; return 0; fi
    if [[ "$BACKEND" == ostree ]]; then
        if change sudo rpm-ostree install --idempotent "${missing[@]}"; then
            package_change_result "$label" "${missing[@]}"; return $?
        fi
        record ОШИБКА "$label" "rpm-ostree не смог подготовить пакеты"; return 1
    fi
    if (( DRY_RUN )); then
        dnf_tx "${options[@]}" install "${missing[@]}"
        record ПЛАН "$label"
        return 0
    fi
    if ! dnf_call repoquery --available --queryformat '%{name}.%{arch}\n' "${missing[@]}"; then
        record ОШИБКА "$label" "не удалось проверить доступность пакетов"; return 1
    fi
    for package in "${missing[@]}"; do
        candidate=""
        if [[ "$package" == *.i686 || "$package" == *."$ARCH" || "$package" == *.noarch ]]; then
            if grep -Fxq -- "$package" "$LAST_OUTPUT"; then candidate="$package"; fi
        else
            name="$package.$ARCH"
            if grep -Fxq -- "$name" "$LAST_OUTPUT"; then candidate="$name"
            elif grep -Fxq -- "$package.noarch" "$LAST_OUTPUT"; then candidate="$package.noarch"; fi
        fi
        if [[ -n "$candidate" ]]; then available+=("$candidate"); else unavailable+=("$package"); fi
    done
    if (( ${#available[@]} )); then
        if ! dnf_tx "${options[@]}" install "${available[@]}"; then record ОШИБКА "$label" "транзакция не завершена"; return 1; fi
        package_change_result "$label" "${available[@]}" || return 1
    fi
    if (( ${#unavailable[@]} )); then
        record ЧАСТИЧНО "$label" "недоступны для $ARCH: ${unavailable[*]}"; return 1
    fi
    return 0
}

atomic_pending() {
    local rc=0
    run rpm-ostree status --pending-exit-77 || rc=$?
    case "$rc" in
        77) return 0 ;;
        0) return 1 ;;
        *) return 2 ;;
    esac
}

latest_kernel() {
    rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core 2>/dev/null | sort -V | tail -n 1
}

update_system() {
    if [[ "$BACKEND" == ostree ]]; then
        if change sudo rpm-ostree upgrade; then
            if (( DRY_RUN )); then record ПЛАН "Обновление системы"; else record ГОТОВО "Проверка и подготовка обновления rpm-ostree"; fi
        else record ОШИБКА "Обновление системы"; fi
    elif dnf_tx upgrade --refresh; then
        if (( DRY_RUN )); then
            record ПЛАН "Обновление системы"
        else
            record ГОТОВО "Обновление системы"
            local kernel
            kernel="$(latest_kernel)"
            if [[ -n "$kernel" && "$kernel" != "$(uname -r)" ]]; then
                REBOOT=1
                record ПЕРЕЗАГРУЗКА "Ядро" "установлено $kernel"
            fi
        fi
    else record ОШИБКА "Обновление системы"; fi
}

# После первого запуска Atomic release-RPM установлен из URL. Переводим
# его в обычную зависимость от репозитория для будущих обновлений Fedora.
atomic_unpin_repo() {
    local package="$1" status local_rpm
    if ! has python3; then
        log "[!] Для проверки локально закреплённых RPM Fusion требуется python3."
        return 0
    fi
    if ! status="$(rpm-ostree status --json 2>>"$LOG_FILE")"; then
        record ЧАСТИЧНО "$package" "не удалось проверить состояние release-пакета"; return 0
    fi
    if ! local_rpm="$(python3 -c '
import json, sys
name = sys.argv[1]
booted = next(d for d in json.load(sys.stdin)["deployments"] if d.get("booted"))
for rpm in booted.get("requested-local-packages", []):
    suffix = rpm.removeprefix(name + "-")
    if rpm.startswith(name + "-") and suffix[:1].isdigit():
        print(rpm)
        break
' "$package" <<< "$status" 2>>"$LOG_FILE")"; then
        record ЧАСТИЧНО "$package" "не удалось разобрать состояние deployments"; return 0
    fi
    if [[ -n "$local_rpm" ]]; then
        if change sudo rpm-ostree update --uninstall "$local_rpm" --install "$package"; then
            package_change_result "Обновляемый release-пакет $package" "$package"
        else record ЧАСТИЧНО "$package" "не удалось заменить закреплённый release-RPM"; fi
    fi
}

ensure_repo() {
    local kind="$1" id="rpmfusion-$1" package="rpmfusion-$1-release"
    local url="https://mirrors.rpmfusion.org/$kind/fedora/$package-$FEDORA_VERSION.noarch.rpm"
    local status repo changed=0
    if [[ "$BACKEND" == ostree ]]; then
        if installed "$package"; then
            record УЖЕ "$id"
            atomic_unpin_repo "$package"
            return 0
        fi
        if change sudo rpm-ostree install --idempotent "$url"; then
            package_change_result "$id" "$package"
            if (( ! DRY_RUN )); then ATOMIC_WAIT=1; fi
            return 0
        fi
        record ОШИБКА "$id"; return 1
    fi
    status="$(repo_status "$id")"
    if [[ -z "$status" ]]; then
        if installed "$package"; then
            record ОШИБКА "$id" "release-пакет установлен, но репозиторий отсутствует в конфигурации"
            return 1
        fi
        if ! dnf_tx install "$url"; then record ОШИБКА "$id"; return 1; fi
        if (( DRY_RUN )); then record ПЛАН "$id"; return 0; fi
        changed=1
        refresh_repo_list || { record ОШИБКА "$id" "не удалось проверить конфигурацию"; return 1; }
    fi
    for repo in "$id" "$id-updates"; do
        status="$(repo_status "$repo")"
        if [[ "$status" == disabled ]]; then
            if ! change sudo dnf5 config-manager setopt "$repo.enabled=1"; then record ОШИБКА "$repo"; return 1; fi
            changed=1
        fi
    done
    if (( DRY_RUN && changed )); then record ПЛАН "$id"; return 0; fi
    if ! refresh_repo_list || [[ "$(repo_status "$id")" != enabled ]]; then record ОШИБКА "$id" "репозиторий не включён"; return 1; fi
    if (( changed )); then record ГОТОВО "$id"; else record УЖЕ "$id" "репозиторий включён"; fi
}

# Полный FFmpeg для DNF. На Atomic предпочитаем расширить системные
# библиотеки через libavcodec-freeworld, избегая удаления базовых RPM.
setup_ffmpeg() {
    if installed ffmpeg; then record УЖЕ "Полный FFmpeg"; return 0; fi
    if [[ "$BACKEND" == ostree ]]; then
        install_packages "FFmpeg и расширенные кодеки Atomic" ffmpeg-free libavcodec-freeworld
        return $?
    fi
    local -a packages=(ffmpeg)
    # Сохраняем 32-битные библиотеки на компьютерах с multilib (например, Steam).
    if [[ "$ARCH" == x86_64 ]] && { installed libavcodec-free.i686 || installed libavcodec-freeworld.i686 || installed ffmpeg-free.i686; }; then
        packages+=(ffmpeg-libs.i686)
    fi
    if (( ! DRY_RUN )); then
        if ! dnf_call repoquery --available --queryformat '%{name}.%{arch}\n' "${packages[@]}" || ! grep -Fxq "ffmpeg.$ARCH" "$LAST_OUTPUT"; then
            record ОШИБКА "FFmpeg" "пакет ffmpeg недоступен для $ARCH"; return 1
        fi
        if (( ${#packages[@]} > 1 )) && ! grep -Fxq ffmpeg-libs.i686 "$LAST_OUTPUT"; then
            record ОШИБКА "FFmpeg" "отсутствуют 32-битные библиотеки для замены установленных"; return 1
        fi
    fi
    if installed ffmpeg-free && (( ${#packages[@]} == 1 )); then
        dnf_tx swap ffmpeg-free ffmpeg --allowerasing
    else
        # На некоторых Spins присутствуют только библиотеки libav*-free.
        dnf_tx install "${packages[@]}" --allowerasing
    fi
    local rc=$?
    if (( rc == 0 )); then package_change_result "Полный FFmpeg" "${packages[@]}"; return $?; fi
    record ОШИБКА "FFmpeg" "не удалось заменить/установить полный пакет"
    return 1
}

setup_codecs() {
    if (( FREE_READY )); then
        if ! setup_ffmpeg && [[ "$BACKEND" == dnf5 ]]; then
            # При конфликте полного FFmpeg предпочитаем сохранить текущую мультимедийную систему.
            if ! installed ffmpeg; then install_packages "Резервный вариант FFmpeg" ffmpeg-free libavcodec-freeworld || true; fi
        fi
    elif ! installed ffmpeg; then
        install_packages "Базовый FFmpeg Fedora" ffmpeg-free || true
    fi
    if [[ "$BACKEND" == dnf5 ]]; then
        local -a options=(--setopt=install_weak_deps=False --exclude=PackageKit-gstreamer-plugin)
        if installed ffmpeg || (( DRY_RUN )); then options+=(--exclude=libavcodec-freeworld --exclude=ffmpeg-free); fi
        if (( ! EXTRAS )); then options+=(--exclude=libheif-freeworld --exclude=pipewire-codec-aptx --exclude=vlc-plugins-freeworld --exclude=obs-studio-freeworld); fi
        if dnf_tx group install multimedia "${options[@]}"; then
            if (( DRY_RUN )); then record ПЛАН "Группа multimedia"; else record ГОТОВО "Группа multimedia"; fi
        else
            record ЧАСТИЧНО "Группа multimedia" "проверяем и устанавливаем плагины отдельно"
        fi
    fi
    install_packages "Базовые плагины GStreamer" gstreamer1 gstreamer1-plugins-base gstreamer1-plugins-good gstreamer1-plugins-bad-free gstreamer1-plugins-ugly-free gstreamer1-plugin-libav || true
    if (( FREE_READY )); then
        install_packages "Дополнительные кодеки GStreamer" gstreamer1-plugins-bad-freeworld gstreamer1-plugins-ugly || true
    else record ПРОПУСК "Дополнительные кодеки GStreamer" "RPM Fusion Free недоступен"; fi
}

setup_mesa() {
    local target_arch
    for target_arch in "$ARCH" i686; do
        if [[ "$target_arch" == i686 ]]; then
            [[ "$ARCH" == x86_64 ]] || continue
            if ! installed mesa-dri-drivers.i686 && ! installed mesa-va-drivers.i686; then continue; fi
        fi
        if installed "mesa-va-drivers-freeworld.$target_arch"; then
            record УЖЕ "VA-API Mesa ($target_arch)"; continue
        fi
        # Начиная с Fedora 44 VA-API поставляется в mesa-dri-drivers.
        # Для прежней раздельной упаковки заменяем только отдельный VA-пакет.
        if (( FEDORA_VERSION < 44 )) && installed "mesa-va-drivers.$target_arch"; then
            if [[ "$BACKEND" == ostree ]]; then
                if change sudo rpm-ostree override remove "mesa-va-drivers.$target_arch" --install "mesa-va-drivers-freeworld.$target_arch"; then
                    package_change_result "VA-API Mesa ($target_arch)" "mesa-va-drivers-freeworld.$target_arch"
                else record ОШИБКА "VA-API Mesa ($target_arch)" "не удалось заменить пакет"; fi
            elif dnf_tx --setopt=allow_downgrade=False swap "mesa-va-drivers.$target_arch" "mesa-va-drivers-freeworld.$target_arch"; then
                package_change_result "VA-API Mesa ($target_arch)" "mesa-va-drivers-freeworld.$target_arch"
            else record ОШИБКА "VA-API Mesa ($target_arch)" "проверьте синхронность версий Mesa в Fedora и RPM Fusion"; fi
        else
            install_packages "VA-API Mesa ($target_arch)" --no-downgrade "mesa-va-drivers-freeworld.$target_arch" || log "[!] При конфликте Mesa повторите этот режим после синхронизации репозиториев."
        fi
    done
}

# Идентифицируем ветку по архитектуре чипа из pci.ids; при неизвестной
# модели или несовместимом наборе GPU требуется явный выбор пользователя.
select_nvidia_branch() {
    local model selected="" candidate
    if [[ -n "$NVIDIA_OVERRIDE" ]]; then printf '%s\n' "$NVIDIA_OVERRIDE"; return 0; fi
    for model in "${NVIDIA_MODELS[@]}"; do
        case "$model" in
            *TU[0-9]*|*GA[0-9]*|*AD[0-9]*|*GB[0-9]*) candidate=akmod-nvidia ;;
            *GM[0-9]*|*GP[0-9]*|*GV[0-9]*) candidate=akmod-nvidia-580xx ;;
            *GK[0-9]*) candidate=akmod-nvidia-470xx ;;
            *GF[0-9]*) candidate=akmod-nvidia-390xx ;;
            *) return 1 ;;
        esac
        if [[ -n "$selected" && "$selected" != "$candidate" ]]; then return 1; fi
        selected="$candidate"
    done
    [[ -n "$selected" ]] || return 1
    printf '%s\n' "$selected"
}

prepare_secure_boot() {
    local key=/etc/pki/akmods/certs/public_key.der
    if [[ "$SECURE_BOOT" == disabled ]]; then return 0; fi
    if [[ "$SECURE_BOOT" == unknown ]]; then
        record ЧАСТИЧНО "NVIDIA Secure Boot" "состояние неизвестно; проверьте mokutil --sb-state"; return 1
    fi
    if [[ "$BACKEND" == ostree ]]; then
        # rpm-ostree строит модули в изолированном окружении. Обычный ключ
        # из /etc/pki/akmods не гарантирует подписанный модуль в deployment.
        record ЧАСТИЧНО "NVIDIA Secure Boot на Atomic" "требуется образ с подписанными модулями или отдельная настройка подписи: https://github.com/fedora-silverblue/issue-tracker/issues/499"
        return 1
    fi
    if has mokutil && [[ -r "$key" ]] && mokutil --test-key "$key" >/dev/null 2>&1; then return 0; fi
    if (( DRY_RUN )); then
        install_packages "Подготовка подписи NVIDIA" akmods mokutil || true
        change sudo kmodgenca -a
        change sudo mokutil --import "$key"
        record ПЛАН "Secure Boot" "установку драйвера продолжить после регистрации MOK и перезагрузки"
        return 1
    fi
    if ! install_packages "Подготовка подписи NVIDIA" akmods mokutil; then return 1; fi
    if ! has kmodgenca || ! has mokutil; then
        REBOOT=1
        record ПЕРЕЗАГРУЗКА "Secure Boot" "после перезагрузки повторите запуск для подготовки ключа"; return 1
    fi
    if [[ ! -t 0 ]]; then
        record ЧАСТИЧНО "Secure Boot" "нужен интерактивный запуск для регистрации ключа MOK"; return 1
    fi
    if ! ask "Подготовить ключ akmods и зарегистрировать его в MOK?"; then
        record ПРОПУСК "NVIDIA" "ожидается ключ Secure Boot"; return 1
    fi
    if [[ ! -r "$key" ]] && ! run sudo kmodgenca -a; then record ОШИБКА "Создание ключа MOK"; return 1; fi
    if run sudo mokutil --import "$key"; then
        REBOOT=1
        record ПЕРЕЗАГРУЗКА "Secure Boot" "при загрузке выберите Enroll MOK, затем повторите режим с --nvidia"
    else record ОШИБКА "Регистрация ключа MOK"; fi
    return 1
}

setup_nvidia() {
    if (( ! HAS_NVIDIA )); then
        if (( NVIDIA_REQUEST )); then record ПРОПУСК "NVIDIA" "видеокарта не обнаружена"; fi
        return
    fi
    local branch="$NVIDIA_INSTALLED" driver_suffix kernel
    if [[ -n "$branch" ]]; then
        record УЖЕ "Драйвер NVIDIA" "$branch"
        if [[ -n "$NVIDIA_OVERRIDE" && "$NVIDIA_OVERRIDE" != "$branch" ]]; then
            record ЧАСТИЧНО "Ветка NVIDIA" "установлен $branch; смена существующей ветки выполняется отдельно"
        fi
    elif [[ -d /sys/module/nvidia ]]; then
        record УЖЕ "Драйвер NVIDIA" "модуль уже загружен, существующая установка сохранена"
        install_packages "VA-API NVIDIA" libva-nvidia-driver || true
        return
    elif (( NVIDIA_REQUEST )); then
        if ! branch="$(select_nvidia_branch)"; then
            record ЧАСТИЧНО "NVIDIA" "ветка не определена однозначно; используйте --nvidia-driver ИМЯ после проверки PCI ID"; return
        fi
        log "Выбран драйвер NVIDIA: $branch"
        if [[ "$branch" == akmod-nvidia-390xx || "$branch" == akmod-nvidia-470xx ]]; then
            log "[!] Ветка $branch предназначена для устаревших GPU и может требовать X11."
            if [[ "${XDG_SESSION_TYPE:-}" == wayland && -z "$NVIDIA_OVERRIDE" ]]; then
                record ЧАСТИЧНО "NVIDIA" "для старой ветки в Wayland требуется явный выбор --nvidia-driver после проверки совместимости"; return
            fi
        fi
        if ! prepare_secure_boot; then return; fi
        if ! install_packages "Драйвер NVIDIA ($branch)" "$branch"; then return; fi
        REBOOT=1
    else
        record ПРОПУСК "NVIDIA" "установка проприетарного драйвера не выбрана"
        return
    fi
    # На Atomic параметры загрузки добавляем только после установки драйвера
    # и только при явном выборе NVIDIA.
    if [[ "$BACKEND" == ostree && "$SECURE_BOOT" == disabled ]] && (( NVIDIA_REQUEST )); then
        if change sudo rpm-ostree kargs --append-if-missing=rd.driver.blacklist=nouveau,nova_core --append-if-missing=modprobe.blacklist=nouveau,nova_core; then
            if (( DRY_RUN )); then record ПЛАН "Параметры загрузки NVIDIA"; else record ГОТОВО "Параметры загрузки NVIDIA"; fi
        else record ЧАСТИЧНО "Параметры загрузки NVIDIA" "не удалось настроить загрузку модуля"; fi
    fi
    # Старые ветки имеют иной набор возможностей и ограниченную поддержку NVDEC.
    case "$branch" in
        akmod-nvidia|akmod-nvidia-open) driver_suffix="" ;;
        akmod-nvidia-580xx) driver_suffix=-580xx ;;
        *) driver_suffix=legacy ;;
    esac
    if [[ "$driver_suffix" != legacy ]]; then
        install_packages "NVDEC/NVENC NVIDIA" "xorg-x11-drv-nvidia${driver_suffix}-cuda-libs" || true
        install_packages "VA-API NVIDIA" libva-nvidia-driver || true
    else record ПРОПУСК "VA-API NVIDIA" "для старой ветки $branch требуется отдельная проверка совместимости"; fi
    if [[ "$BACKEND" == dnf5 ]]; then
        if (( DRY_RUN )); then
            log "[ПЛАН] Проверка akmods и модуля для последнего установленного ядра."
        else
            kernel="$(latest_kernel)"
            if [[ -z "$kernel" ]] || ! has modinfo; then
                record ЧАСТИЧНО "Модуль ядра NVIDIA" "не удалось определить ядро или modinfo отсутствует"
            elif run modinfo -k "$kernel" -F version nvidia; then
                record ГОТОВО "Модуль ядра NVIDIA" "$kernel"
            elif has akmods && run sudo akmods --kernels "$kernel" && run modinfo -k "$kernel" -F version nvidia; then
                REBOOT=1; record ГОТОВО "Модуль ядра NVIDIA" "$kernel"
            else record ЧАСТИЧНО "Модуль ядра NVIDIA" "сборка не подтверждена; см. лог akmods"; fi
            if [[ "$SECURE_BOOT" == enabled && -n "$kernel" ]]; then
                if [[ -n "$(modinfo -k "$kernel" -F signer nvidia 2>/dev/null)" ]]; then
                    record ГОТОВО "Подпись модуля NVIDIA"
                else record ЧАСТИЧНО "Подпись модуля NVIDIA" "подпись не обнаружена"; fi
            fi
        fi
    fi
}

setup_acceleration() {
    install_packages "Средства диагностики VA-API" libva-utils || true
    if (( HAS_AMD )) || { (( HAS_NVIDIA && ! NVIDIA_REQUEST )) && [[ -d /sys/module/nouveau ]]; }; then
        if (( FREE_READY )); then setup_mesa; else record ПРОПУСК "VA-API Mesa Freeworld" "RPM Fusion Free недоступен"; fi
    fi
    if (( HAS_INTEL && INTEL_LEGACY )); then
        if (( FREE_READY )); then install_packages "VA-API Intel i965" libva-intel-driver || true
        else record ПРОПУСК "VA-API Intel i965" "RPM Fusion Free недоступен"; fi
    fi
    if (( HAS_INTEL && INTEL_MODERN )); then
        if (( NONFREE_READY && FREE_READY )); then
            install_packages "VA-API Intel iHD" intel-media-driver || install_packages "VA-API Intel iHD (Fedora)" libva-intel-media-driver || true
        else install_packages "VA-API Intel iHD (Fedora)" libva-intel-media-driver || true; fi
    fi
    if (( NVIDIA_REQUEST && ! NONFREE_READY )); then
        record ПРОПУСК "Установка NVIDIA" "RPM Fusion Nonfree недоступен"
        NVIDIA_REQUEST=0
    fi
    setup_nvidia
    if (( ! HAS_AMD && ! HAS_INTEL && ! HAS_NVIDIA )); then record ПРОПУСК "Специальные драйверы GPU" "нет поддерживаемого PCI GPU"; fi
}

setup_extras() {
    install_packages "Изображения HEIC/HEIF" libheif-freeworld || true
    if installed pipewire; then install_packages "Bluetooth aptX" pipewire-codec-aptx || true; fi
    if installed vlc || installed vlc-libs; then install_packages "Кодеки VLC" vlc-plugins-freeworld || true; fi
    if installed obs-studio; then install_packages "Кодеки OBS Studio" obs-studio-freeworld || true; fi
    if [[ "$BACKEND" == dnf5 && "$(repo_status fedora-cisco-openh264)" == enabled ]] && (( ! SKIP_CISCO )); then
        install_packages "Cisco OpenH264 для GStreamer" gstreamer1-plugin-openh264 || true
        # mozilla-openh264 удалён из новых Fedora; проверяем только старые выпуски.
        if (( FEDORA_VERSION < 44 )) && installed firefox; then install_packages "OpenH264 Firefox" mozilla-openh264 || true; fi
    fi
}

firmware_step() {
    if ! has fwupdmgr; then record ПРОПУСК "Прошивки" "fwupd отсутствует"; return; fi
    if (( DRY_RUN )); then
        if [[ "$MODE" != diagnose ]]; then change sudo fwupdmgr refresh; fi
        change fwupdmgr get-updates
        if [[ "$FIRMWARE" == install || "$FIRMWARE" == offer ]]; then log "[ПЛАН] fwupdmgr update — после подтверждения и при наличии обновлений."; fi
        record ПЛАН "Прошивки"; return
    fi
    local rc=0
    if [[ "$MODE" != diagnose ]]; then
        run sudo fwupdmgr refresh || rc=$?
        if (( rc != 0 && rc != 2 )); then record ЧАСТИЧНО "Метаданные прошивок" "не удалось обновить"; fi
    fi
    rc=0
    run fwupdmgr get-updates --no-reboot-check || rc=$?
    case "$rc" in
        2) record УЖЕ "Прошивки" "нет доступных обновлений"; return ;;
        0) ;;
        *) record ОШИБКА "Проверка прошивок" "код $rc"; return ;;
    esac
    if [[ "$FIRMWARE" == check ]]; then record ГОТОВО "Прошивки" "проверка завершена, доступные обновления в логе"; return; fi
    if [[ "$FIRMWARE" != install ]] || (( ! ASSUME_YES )); then
        if ! ask "Установить доступные обновления прошивок?"; then record ПРОПУСК "Обновление прошивок" "ожидается подтверждение"; return; fi
    fi
    local -a options=(--no-reboot-check)
    (( ASSUME_YES )) && options+=(--assume-yes)
    rc=0
    run sudo fwupdmgr update "${options[@]}" || rc=$?
    case "$rc" in
        0) REBOOT=1; record ГОТОВО "Обновление прошивок" "проверьте необходимость перезагрузки" ;;
        2) record УЖЕ "Обновление прошивок" "нет обновлений" ;;
        *) record ОШИБКА "Обновление прошивок" "код $rc" ;;
    esac
}

flatpak_step() {
    if ! has flatpak; then record ПРОПУСК "Flatpak" "не установлен"; return; fi
    local scope refs
    local -a options=()
    (( ASSUME_YES )) && options+=(--assumeyes)
    for scope in user system; do
        if ! refs="$(flatpak list "--$scope" --columns=ref 2>>"$LOG_FILE")"; then record ОШИБКА "Flatpak ($scope)" "не удалось получить список"; continue; fi
        if [[ -z "$refs" ]]; then record ПРОПУСК "Flatpak ($scope)" "нет установленных пакетов"; continue; fi
        if change flatpak update "--$scope" "${options[@]}"; then
            if (( DRY_RUN )); then record ПЛАН "Обновление Flatpak ($scope)"; else record ГОТОВО "Обновление Flatpak ($scope)"; fi
        else record ОШИБКА "Обновление Flatpak ($scope)"; fi
    done
}

# Сведения и тесты выполняются от исходного пользователя, включая VA-API и PipeWire.
refresh_gstreamer_registry() {
    if ! has gst-inspect-1.0; then return; fi
    # gst-libav регистрирует кодеки, доступные в загруженных библиотеках FFmpeg.
    # При замене библиотек сам файл плагина может не измениться, поэтому
    # GStreamer продолжает читать устаревшие сведения из своего кэша.
    local registry="${GST_REGISTRY_1_0:-${GST_REGISTRY:-${XDG_CACHE_HOME:-$HOME/.cache}/gstreamer-1.0/registry.$(uname -m).bin}}"
    if [[ -L "$registry" ]]; then
        registry="$(readlink -f -- "$registry")" || {
            record ЧАСТИЧНО "Кэш GStreamer" "не удалось разрешить путь к реестру"; return;
        }
    fi
    local cache_dir temporary
    cache_dir="$(dirname -- "$registry")"
    if ! mkdir -p -- "$cache_dir" || ! temporary="$(mktemp -d "$cache_dir/.post-install-registry.XXXXXX")"; then
        record ЧАСТИЧНО "Кэш GStreamer" "не удалось создать временный реестр"; return
    fi
    # Сканируем плагины в новый файл и заменяем старый кэш только после успеха.
    if timeout 30s env GST_REGISTRY_1_0="$temporary/registry.bin" GST_REGISTRY_UPDATE=yes gst-inspect-1.0 >>"$LOG_FILE" 2>&1 &&
        [[ -s "$temporary/registry.bin" ]] && mv -fT -- "$temporary/registry.bin" "$registry"; then
        record ГОТОВО "Кэш GStreamer" "пересоздан с актуальными библиотеками и драйверами"
    else
        record ЧАСТИЧНО "Кэш GStreamer" "не удалось пересоздать реестр плагинов"
    fi
    rm -rf -- "$temporary"
}

report_system() {
    log ""
    log "========== Диагностика конфигурации =========="
    if [[ "$BACKEND" == dnf5 ]] && has dnf5; then
        run env LC_ALL=C dnf5 --setopt="logdir=$WORK_DIR" repo list --all || record ЧАСТИЧНО "Репозитории" "список недоступен"
    elif [[ "$BACKEND" == ostree ]]; then run rpm-ostree status || true
    elif has bootc; then run bootc status || true; fi
    rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort | grep -E '^(ffmpeg|libav(codec|format|util|device|filter)|libsw(scale|resample)|gstreamer1|mesa-(va|dri|vdpau)|libva|intel-media-driver|akmod-nvidia|xorg-x11-drv-nvidia|pipewire|wireplumber|libheif|rpmfusion)' | tee -a "$LOG_FILE" || true
    if has flatpak; then
        run flatpak list --app --columns=application,runtime,origin,installation || true
        run flatpak list --runtime --columns=application,branch,origin,installation || true
    fi
    if (( HAS_NVIDIA )) && has modinfo; then run modinfo -F version nvidia || true; fi
    if has wpctl && [[ -n "${XDG_RUNTIME_DIR:-}" ]]; then
        if run timeout 10s wpctl status; then record ГОТОВО "PipeWire/WirePlumber" "аудиосервис отвечает"; else record ЧАСТИЧНО "PipeWire/WirePlumber" "нет ответа в текущей сессии"; fi
    else record ПРОПУСК "PipeWire/WirePlumber" "нет доступной пользовательской аудиосессии"; fi
}

FF_ENCODERS=""; FF_DECODERS=""
VIDEO_FILES=()
VIDEO_CODECS=()
codec_available() { awk -v name="$2" '$2 == name {found=1} END {exit !found}' <<< "$1"; }
decoder_available() { awk -v name="$1" '$2 == name || index($0, "(codec " name ")") {found=1} END {exit !found}' <<< "$FF_DECODERS"; }

video_test() {
    local codec="$1" extension="$2"; shift 2
    local encoder candidate file="$WORK_DIR/video-$codec.$extension"
    if ! decoder_available "$codec"; then record ЧАСТИЧНО "Видео $codec" "декодер отсутствует"; return; fi
    encoder=""
    for candidate in "$@"; do if codec_available "$FF_ENCODERS" "$candidate"; then encoder="$candidate"; break; fi; done
    if [[ -z "$encoder" ]]; then record "НЕ ПРОВЕРЕНО" "Видео $codec" "декодер есть, тестовый кодировщик отсутствует"; return; fi
    local -a options=()
    case "$encoder" in libx264|libx265) options=(-preset ultrafast) ;; libvpx*) options=(-deadline realtime) ;; libaom-av1) options=(-cpu-used 8) ;; libsvtav1) options=(-preset 12) ;; esac
    if run timeout 35s ffmpeg -hide_banner -loglevel error -nostdin -y -f lavfi -i 'testsrc2=duration=0.4:size=320x240:rate=25' -an -pix_fmt yuv420p -threads 2 -c:v "$encoder" "${options[@]}" "$file" && [[ -s "$file" ]] &&
        run timeout 20s ffmpeg -hide_banner -loglevel error -nostdin -xerror -i "$file" -f null -; then
        VIDEO_FILES+=("$file"); VIDEO_CODECS+=("$codec")
        record ГОТОВО "Видео $codec" "кодирование и декодирование"
        gstreamer_test "$codec" "$file"
    else record ЧАСТИЧНО "Видео $codec" "ошибка кодирования/декодирования"; fi
}

audio_test() {
    local codec="$1" encoder="$2" extension="$3" file="$WORK_DIR/audio-$1.$3"
    if ! decoder_available "$codec"; then record ЧАСТИЧНО "Аудио $codec" "декодер отсутствует"; return; fi
    if ! codec_available "$FF_ENCODERS" "$encoder"; then record "НЕ ПРОВЕРЕНО" "Аудио $codec" "декодер есть, кодировщик отсутствует"; return; fi
    if run timeout 20s ffmpeg -hide_banner -loglevel error -nostdin -y -f lavfi -i 'sine=frequency=1000:duration=0.5:sample_rate=48000' -ac 2 -c:a "$encoder" "$file" && [[ -s "$file" ]] &&
        run timeout 20s ffmpeg -hide_banner -loglevel error -nostdin -xerror -i "$file" -f null -; then
        record ГОТОВО "Аудио $codec" "кодирование и декодирование"
        gstreamer_test "$codec" "$file"
    else record ЧАСТИЧНО "Аудио $codec" "ошибка кодирования/декодирования"; fi
}

gstreamer_test() {
    if ! has gst-launch-1.0; then return; fi
    if run timeout 20s gst-launch-1.0 -q filesrc "location=$2" '!' decodebin '!' fakesink; then
        record ГОТОВО "GStreamer $1" "файл декодируется"
    else record ЧАСТИЧНО "GStreamer $1" "не удалось декодировать файл"; fi
}

gstreamer_capabilities() {
    if ! has gst-inspect-1.0; then record "НЕ ПРОВЕРЕНО" "GStreamer" "нет gst-inspect-1.0"; return; fi
    local elements format pattern
    if ! elements="$(timeout 20s gst-inspect-1.0 2>>"$LOG_FILE")"; then
        record ЧАСТИЧНО "GStreamer" "не удалось получить список элементов"; return
    fi
    printf '\n--- GStreamer elements ---\n%s\n' "$elements" >> "$LOG_FILE"
    while IFS='|' read -r format pattern; do
        if grep -E ":[[:space:]]+(${pattern}):" <<< "$elements" >/dev/null; then
            record ГОТОВО "Декодер GStreamer $format" "элемент доступен"
        else record ЧАСТИЧНО "Декодер GStreamer $format" "элемент не найден"; fi
    done <<'FORMATS'
H.264|avdec_h264|openh264dec|vah264dec|vah264lpdec
HEVC|avdec_hevc|libde265dec|vah265dec|vah265lpdec
AV1|avdec_av1|av1dec|dav1ddec|vaav1dec
VP8|avdec_vp8|vp8dec|vavp8dec
VP9|avdec_vp9|vp9dec|vavp9dec
MP3|avdec_mp3|avdec_mp3float|mpg123audiodec
AAC|avdec_aac|faad
Opus|opusdec|avdec_opus
FLAC|flacdec|avdec_flac
Vorbis|vorbisdec|avdec_vorbis
AC3|avdec_ac3|a52dec
E-AC3|avdec_eac3
FORMATS
}

software_tests() {
    gstreamer_capabilities
    if ! has ffmpeg; then
        if (( CODECS )); then record ЧАСТИЧНО "FFmpeg" "команда ffmpeg не найдена после установки"
        else record "НЕ ПРОВЕРЕНО" "FFmpeg" "команда ffmpeg не найдена"; fi
        return
    fi
    run ffmpeg -hide_banner -version || true
    FF_ENCODERS="$(ffmpeg -hide_banner -encoders 2>>"$LOG_FILE")" || { record ОШИБКА "Список кодировщиков FFmpeg"; return; }
    FF_DECODERS="$(ffmpeg -hide_banner -decoders 2>>"$LOG_FILE")" || { record ОШИБКА "Список декодеров FFmpeg"; return; }
    printf '\n--- FFmpeg encoders ---\n%s\n--- FFmpeg decoders ---\n%s\n' "$FF_ENCODERS" "$FF_DECODERS" >> "$LOG_FILE"
    run ffmpeg -hide_banner -formats || true
    if ! has gst-launch-1.0; then record "НЕ ПРОВЕРЕНО" "GStreamer" "нет gst-launch-1.0"; fi
    video_test h264 mp4 libx264 libopenh264
    video_test hevc mkv libx265
    video_test av1 mkv libsvtav1 libaom-av1
    video_test vp8 webm libvpx
    video_test vp9 webm libvpx-vp9
    video_test mpeg2video mpg mpeg2video
    audio_test mp3 libmp3lame mp3
    audio_test aac aac m4a
    audio_test opus libopus ogg
    audio_test flac flac flac
    audio_test vorbis libvorbis ogg
    audio_test ac3 ac3 ac3
    audio_test eac3 eac3 eac3
}

profile_for_codec() {
    case "$1" in
        h264) printf '%s' 'VAProfileH264(Main|High|ConstrainedBaseline)[[:space:]]' ;;
        hevc) printf '%s' 'VAProfileHEVCMain[[:space:]]' ;;
        av1) printf '%s' 'VAProfileAV1Profile0' ;;
        vp8) printf '%s' 'VAProfileVP8' ;;
        vp9) printf '%s' 'VAProfileVP9Profile0' ;;
        mpeg2video) printf '%s' 'VAProfileMPEG2(Main|Simple)' ;;
        *) return 1 ;;
    esac
}

hardware_tests() {
    if ! has vainfo; then record "НЕ ПРОВЕРЕНО" "VA-API" "vainfo отсутствует (libva-utils)"; return; fi
    local node driver profiles i profile tested=0 found=0
    local -a va_env=()
    for node in /dev/dri/renderD*; do
        [[ -e "$node" ]] || continue
        found=1
        va_env=()
        driver="$(readlink -f "/sys/class/drm/${node##*/}/device/driver" 2>/dev/null || true)"
        if [[ "${driver##*/}" == nvidia ]]; then va_env=(env LIBVA_DRIVER_NAME=nvidia NVD_BACKEND=direct); fi
        if ! run timeout 15s "${va_env[@]}" vainfo --display drm --device "$node"; then
            record "НЕ ПРОВЕРЕНО" "VA-API $node" "инициализация не удалась или нет доступа к устройству"; continue
        fi
        profiles="$(cat "$LAST_OUTPUT")"
        if ! grep -q 'VAEntrypointVLD' <<< "$profiles"; then record ПРОПУСК "VA-API $node" "нет профилей аппаратного декодирования"; continue; fi
        record ГОТОВО "VA-API $node" "драйвер сообщает о возможностях декодирования"
        tested=0
        for i in "${!VIDEO_FILES[@]}"; do
            profile="$(profile_for_codec "${VIDEO_CODECS[$i]}")" || continue
            if ! grep -E "${profile}.*VAEntrypointVLD" <<< "$profiles" >/dev/null; then
                record ПРОПУСК "VA-API ${VIDEO_CODECS[$i]} $node" "профиль не предоставляется драйвером"; continue
            fi
            tested=1
            # hwdownload требует аппаратные кадры; программный fallback не считается успехом.
            if run timeout 25s "${va_env[@]}" ffmpeg -hide_banner -loglevel error -nostdin -xerror -hwaccel vaapi -hwaccel_device "$node" -hwaccel_output_format vaapi -i "${VIDEO_FILES[$i]}" -an -vf 'hwdownload,format=nv12' -f null -; then
                record ГОТОВО "Аппаратное декодирование ${VIDEO_CODECS[$i]} $node"
            else record ЧАСТИЧНО "Аппаратное декодирование ${VIDEO_CODECS[$i]} $node" "профиль заявлен, тест не прошёл"; fi
        done
        if (( ! tested )); then record "НЕ ПРОВЕРЕНО" "Аппаратное декодирование $node" "нет подходящего тестового файла"; fi
    done
    if (( ! found )); then record ПРОПУСК "VA-API" "нет DRM render-устройств в текущей среде"; fi
}

# Независимые этапы продолжаются после ошибок. Операции, которым нужен
# RPM Fusion, выполняются только после успешной настройки репозитория.
FREE_READY=1
NONFREE_READY=1
if [[ "$MODE" != diagnose && "$BACKEND" == ostree ]] && (( ! DRY_RUN )); then
    pending_rc=0
    atomic_pending || pending_rc=$?
    if (( pending_rc == 0 )); then ATOMIC_WAIT=1; REBOOT=1; record ПЕРЕЗАГРУЗКА "Atomic" "уже подготовлен deployment; повторите установку после загрузки в него"
    elif (( pending_rc == 2 )); then ATOMIC_WAIT=1; record ОШИБКА "Atomic" "не удалось определить состояние deployments"; fi
fi
if (( ! ATOMIC_WAIT )); then
    (( UPDATE )) && update_system
    if (( NEED_FREE )); then ensure_repo free || FREE_READY=0; fi
    if (( WANT_NONFREE )); then
        if (( FREE_READY )); then ensure_repo nonfree || NONFREE_READY=0
        else NONFREE_READY=0; record ПРОПУСК "RPM Fusion Nonfree" "не удалось подключить Free"; fi
    fi
    if (( ATOMIC_WAIT )); then record ПЕРЕЗАГРУЗКА "Atomic" "репозитории подготовлены; перезагрузитесь перед установкой кодеков и драйверов"; fi
fi
if (( ! ATOMIC_WAIT )); then
    (( CODECS )) && setup_codecs
    (( ACCEL )) && setup_acceleration
    if (( EXTRAS )); then
        if (( FREE_READY )); then setup_extras; else record ПРОПУСК "Дополнительные кодеки" "RPM Fusion Free недоступен"; fi
    fi
fi
if [[ "$BACKEND" == ostree && "$MODE" != diagnose ]] && (( ! ATOMIC_WAIT && ! DRY_RUN )); then
    pending_rc=0
    atomic_pending || pending_rc=$?
    if (( pending_rc == 0 )); then ATOMIC_CHANGED=1; REBOOT=1
    elif (( pending_rc == 2 )); then record ЧАСТИЧНО "Atomic" "не удалось проверить итоговый deployment"; fi
fi
[[ "$FIRMWARE" != none ]] && firmware_step
(( FLATPAK )) && flatpak_step

if (( DRY_RUN )); then
    if (( UPDATE || CODECS || ACCEL || EXTRAS )); then record ПЛАН "Кэш GStreamer" "обновление после установки пакетов"; fi
    record ПЛАН "Диагностика" "сведения о пакетах, репозиториях, Flatpak и аудиосессии"
    (( TESTS )) && record ПЛАН "Мультимедийные тесты" "FFmpeg, GStreamer и аппаратное декодирование по каждому DRM-устройству"
else
    if [[ "$MODE" != diagnose ]] && (( ! ATOMIC_CHANGED && ! ATOMIC_WAIT && (UPDATE || CODECS || ACCEL || EXTRAS) )); then
        refresh_gstreamer_registry
    fi
    report_system
    if (( TESTS )); then
        if (( ATOMIC_CHANGED || ATOMIC_WAIT )); then record "НЕ ПРОВЕРЕНО" "Мультимедийные тесты" "настройки вступят в силу после перезагрузки"
        else software_tests; hardware_tests; fi
    fi
fi
finish
exit "$ISSUES"

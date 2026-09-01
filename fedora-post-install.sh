#!/usr/bin/env bash
#
# fedora-post-install.sh
# Пост-установочная настройка Fedora (dnf5): обновление, RPM Fusion,
# кодеки, VA-API (аппаратное ускорение видео), прошивки, опционально NVIDIA,
# авто-тест видео/аудио.
#
# Запуск: chmod +x fedora-post-install.sh && ./fedora-post-install.sh
#

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
LOG_FILE="${SCRIPT_DIR}/fedora-post-install-$(date +%Y%m%d-%H%M%S).log"
FEDORA_VERSION="$(rpm -E %fedora)"

log() {
    echo -e "\n\033[1;32m==>\033[0m $1" | tee -a "$LOG_FILE"
}

warn() {
    echo -e "\033[1;33m[!]\033[0m $1" | tee -a "$LOG_FILE"
}

fail() {
    echo -e "\033[1;31m[ОШИБКА]\033[0m $1" | tee -a "$LOG_FILE"
    exit 1
}

run() {
    echo "+ $(printf '%q ' "$@")" >> "$LOG_FILE"
    "$@" 2>&1 | tee -a "$LOG_FILE"
}

STEP_SUMMARY=()

summarize() {
    STEP_SUMMARY+=("$1")
}

# Не запускать от root напрямую — sudo вызывается по мере необходимости
if [[ "$EUID" -eq 0 ]]; then
    fail "Не запускайте скрипт через sudo/root напрямую. Запустите от обычного пользователя — sudo будет запрошен там, где нужно."
fi

log "Обнаружена Fedora ${FEDORA_VERSION}. Лог: ${LOG_FILE}"
read -rp "Продолжить настройку? [Y/n] " confirm
confirm="${confirm:-Y}"
if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    echo "Отменено пользователем."
    exit 0
fi

# 1. Отключить проблемный Cisco-репозиторий (openh264) — ДО обновления системы.
#    Пакет openh264 качается напрямую с CDN Cisco (не с зеркал Fedora), и этот
#    CDN нестабилен/недоступен из некоторых сетей — из-за этого `dnf update`
#    падает с ошибкой вида "Cannot download .../openh264-*.rpm: All mirrors
#    were tried". Отключаем репозиторий заранее, чтобы update его не трогал.
log "Шаг 1/10: Отключение fedora-cisco-openh264"
if dnf repolist --all 2>/dev/null | grep -q fedora-cisco-openh264; then
    run sudo dnf config-manager setopt fedora-cisco-openh264.enabled=0
    summarize "Шаг 1/10 Отключение fedora-cisco-openh264: выполнено"
else
    warn "Репозиторий fedora-cisco-openh264 не найден, пропускаю"
    summarize "Шаг 1/10 Отключение fedora-cisco-openh264: пропущено (репозиторий не найден)"
fi

# 2. Обновление системы
log "Шаг 2/10: Обновление системы"
run sudo dnf update -y
summarize "Шаг 2/10 Обновление системы: выполнено"

# 3. Подключение RPM Fusion (free + nonfree)
log "Шаг 3/10: Подключение RPM Fusion"
if ! rpm -q rpmfusion-free-release &>/dev/null || ! rpm -q rpmfusion-nonfree-release &>/dev/null; then
    run sudo dnf install -y \
        "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${FEDORA_VERSION}.noarch.rpm" \
        "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${FEDORA_VERSION}.noarch.rpm"
    summarize "Шаг 3/10 Подключение RPM Fusion: выполнено"
else
    warn "RPM Fusion (free и nonfree) уже подключены, пропускаю"
    summarize "Шаг 3/10 Подключение RPM Fusion: пропущено (уже подключён)"
fi

run sudo dnf makecache

# 4. Аппаратное ускорение видео (VA-API) — ДО установки групп кодеков.
#    ffmpeg-free и mesa-va-drivers уже стоят в базовой системе, поэтому swap
#    делаем сразу; иначе группы sound-and-video/multimedia сначала подтянут
#    "свободные" версии, а затем их же придётся заменять — лишняя загрузка.
log "Шаг 4/10: Настройка VA-API (аппаратное ускорение видео)"
run sudo dnf swap -y ffmpeg-free ffmpeg --allowerasing
if rpm -q mesa-va-drivers &>/dev/null; then
    run sudo dnf swap -y mesa-va-drivers mesa-va-drivers-freeworld
else
    warn "Пакет mesa-va-drivers не найден, пропускаю замену на freeworld-версию"
fi
if rpm -q mesa-vdpau-drivers &>/dev/null; then
    run sudo dnf swap -y mesa-vdpau-drivers mesa-vdpau-drivers-freeworld
else
    warn "Пакет mesa-vdpau-drivers не найден, пропускаю замену на freeworld-версию"
fi
run sudo dnf install -y libva-utils
summarize "Шаг 4/10 Настройка VA-API (ffmpeg + mesa-va/vdpau-drivers-freeworld): выполнено"
warn "Если сразу после релиза новой Mesa swap mesa-va-drivers/mesa-vdpau-drivers упадёт из-за рассинхрона версий между Fedora и RPM Fusion — подождите 2-3 дня и повторите: sudo dnf clean all && sudo dnf swap mesa-va-drivers mesa-va-drivers-freeworld"

# 5. Кодеки
log "Шаг 5/10: Установка кодеков (sound-and-video, multimedia)"
run sudo dnf group install -y sound-and-video
run sudo dnf group upgrade -y multimedia \
    --setopt="install_weak_deps=False" \
    --exclude=PackageKit-gstreamer-plugin
summarize "Шаг 5/10 Установка кодеков: выполнено"

# 6. Прошивки
log "Шаг 6/10: Обновление прошивок (fwupd)"
run sudo fwupdmgr refresh --force || warn "fwupdmgr refresh завершился с ошибкой (может не быть подходящих обновлений — не критично)"
run sudo fwupdmgr get-updates || warn "Нет доступных обновлений прошивок"
read -rp "Установить обновления прошивок сейчас? [y/N] " fwupd_confirm
if [[ "$fwupd_confirm" =~ ^[Yy]$ ]]; then
    run sudo fwupdmgr update
    summarize "Шаг 6/10 Обновление прошивок: установлены"
else
    warn "Обновление прошивок пропущено пользователем"
    summarize "Шаг 6/10 Обновление прошивок: пропущено пользователем"
fi

# 7. NVIDIA (опционально)
log "Шаг 7/10: Проверка видеокарты"
if lspci | grep -iq nvidia; then
    warn "Обнаружена видеокарта NVIDIA"
    read -rp "Установить akmod-nvidia? [y/N] " nvidia_confirm
    if [[ "$nvidia_confirm" =~ ^[Yy]$ ]]; then
        run sudo dnf install -y akmod-nvidia
        warn "После установки akmod-nvidia требуется перезагрузка и время на сборку модуля ядра (проверить: modinfo -F version nvidia)"
        summarize "Шаг 7/10 NVIDIA: akmod-nvidia установлен (нужна перезагрузка)"
    else
        summarize "Шаг 7/10 NVIDIA: обнаружена, установка пропущена пользователем"
    fi
else
    log "Дискретная видеокарта NVIDIA не обнаружена, пропускаю (интегрированная графика — драйверы уже установлены системой)"
    summarize "Шаг 7/10 NVIDIA: не обнаружена, пропущено"
fi

# 8. Автоматический тест видео и аудио (кодирование + VA-API)
log "Шаг 8/10: Автоматический тест видео и аудио"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

VIDEO_TEST_OK=1
AUDIO_TEST_OK=1

log "Кодирование тестового видеоролика (libx264)"
if run ffmpeg -y -f lavfi -i "testsrc=duration=3:size=1280x720:rate=30" \
    -c:v libx264 "${TEST_DIR}/video-test.mp4"; then
    if [[ -s "${TEST_DIR}/video-test.mp4" ]]; then
        log "Видео закодировано успешно: ${TEST_DIR}/video-test.mp4"
    else
        warn "Файл видео пуст или не создан"
        VIDEO_TEST_OK=0
    fi
else
    warn "Кодирование тестового видео завершилось с ошибкой"
    VIDEO_TEST_OK=0
fi

log "Проверка аппаратного декодирования (VA-API)"
if run vainfo; then
    log "VA-API отвечает, аппаратное ускорение доступно"
else
    warn "vainfo завершился с ошибкой — аппаратное ускорение может быть недоступно"
    VIDEO_TEST_OK=0
fi

log "Генерация и кодирование тестового аудиотона"
if run ffmpeg -y -f lavfi -i "sine=frequency=1000:duration=3" \
    -c:a libmp3lame "${TEST_DIR}/audio-test.mp3"; then
    if [[ -s "${TEST_DIR}/audio-test.mp3" ]]; then
        log "Аудио закодировано успешно: ${TEST_DIR}/audio-test.mp3"
    else
        warn "Файл аудио пуст или не создан"
        AUDIO_TEST_OK=0
    fi
else
    warn "Кодирование тестового аудио завершилось с ошибкой"
    AUDIO_TEST_OK=0
fi

if [[ "$VIDEO_TEST_OK" -eq 1 ]]; then
    summarize "Шаг 8/10 Тест видео (кодирование + VA-API): успешно"
else
    summarize "Шаг 8/10 Тест видео (кодирование + VA-API): ЕСТЬ ПРОБЛЕМЫ, см. лог"
fi

if [[ "$AUDIO_TEST_OK" -eq 1 ]]; then
    summarize "Шаг 8/10 Тест аудио (генерация + кодирование): успешно"
else
    summarize "Шаг 8/10 Тест аудио (генерация + кодирование): ЕСТЬ ПРОБЛЕМЫ, см. лог"
fi

# 9. Финальная проверка
log "Шаг 9/10: Проверка результата"
{
    echo "--- dnf repolist --all ---"
    dnf repolist --all
    echo
    echo "--- dnf group list --installed ---"
    dnf group list --installed
    echo
    echo "--- ffmpeg version ---"
    ffmpeg -version | head -n1 || true
    echo
    echo "--- gstreamer1-plugins ---"
    rpm -qa | grep gstreamer1-plugins || true
    echo
    echo "--- mesa-va/vdpau-drivers ---"
    rpm -qa | grep -E 'mesa-(va|vdpau)-drivers' || true
    echo
    echo "--- vainfo ---"
    vainfo 2>&1 || true
    echo
    echo "--- fwupdmgr get-devices ---"
    fwupdmgr get-devices 2>&1 || true
} | tee -a "$LOG_FILE"

# 10. Сводка по шагам
log "Шаг 10/10: Сводка по шагам"
{
    for line in "${STEP_SUMMARY[@]}"; do
        echo "  - ${line}"
    done
} | tee -a "$LOG_FILE"

log "Готово. Полный лог сохранён в: ${LOG_FILE}"
warn "Рекомендуется перезагрузить систему, особенно если устанавливались akmod-nvidia или обновления прошивок."

echo
echo "Для теста воспроизведения вручную:"
echo "  ffmpeg -f lavfi -i testsrc=duration=5:size=1280x720:rate=30 -c:v libx264 test.mp4 && ffplay test.mp4"
echo "  ffmpeg -f lavfi -i sine=frequency=1000:duration=5 test.mp3 && ffplay test.mp3"
echo

read -rp "Нажмите Enter, чтобы закрыть окно... " _

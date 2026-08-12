#!/usr/bin/env bash
#
# fedora-post-install.sh
# Пост-установочная настройка Fedora 44 (dnf5): обновление, RPM Fusion,
# кодеки, VA-API, прошивки, опционально NVIDIA.
#
# Запуск: chmod +x fedora-post-install.sh && ./fedora-post-install.sh
#

set -euo pipefail

LOG_FILE="$HOME/fedora-post-install-$(date +%Y%m%d-%H%M%S).log"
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
    echo "+ $*" >> "$LOG_FILE"
    "$@" 2>&1 | tee -a "$LOG_FILE"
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

# 1. Обновление системы
log "Шаг 1/8: Обновление системы"
run sudo dnf update -y

# 2. Отключить проблемный Cisco-репозиторий (openh264)
log "Шаг 2/8: Отключение fedora-cisco-openh264"
if dnf repolist --all 2>/dev/null | grep -q fedora-cisco-openh264; then
    run sudo dnf config-manager setopt fedora-cisco-openh264.enabled=0
else
    warn "Репозиторий fedora-cisco-openh264 не найден, пропускаю"
fi

# 3. Подключение RPM Fusion (free + nonfree)
log "Шаг 3/8: Подключение RPM Fusion"
if ! rpm -q rpmfusion-free-release &>/dev/null; then
    run sudo dnf install -y \
        "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${FEDORA_VERSION}.noarch.rpm" \
        "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${FEDORA_VERSION}.noarch.rpm"
else
    warn "RPM Fusion уже подключён, пропускаю"
fi

run sudo dnf makecache

# 4. Кодеки
log "Шаг 4/8: Установка кодеков (sound-and-video, multimedia)"
run sudo dnf group install -y sound-and-video
run sudo dnf group upgrade -y multimedia \
    --setopt="install_weak_deps=False" \
    --exclude=PackageKit-gstreamer-plugin

# 5. Аппаратное ускорение видео (VA-API)
log "Шаг 5/8: Настройка VA-API (аппаратное ускорение видео)"
run sudo dnf swap -y ffmpeg-free ffmpeg --allowerasing
run sudo dnf install -y libva-utils

# 6. Прошивки
log "Шаг 6/8: Обновление прошивок (fwupd)"
run sudo fwupdmgr refresh --force || warn "fwupdmgr refresh завершился с ошибкой (может не быть подходящих обновлений — не критично)"
run sudo fwupdmgr get-updates || warn "Нет доступных обновлений прошивок"
read -rp "Установить обновления прошивок сейчас? [y/N] " fwupd_confirm
if [[ "$fwupd_confirm" =~ ^[Yy]$ ]]; then
    run sudo fwupdmgr update
else
    warn "Обновление прошивок пропущено пользователем"
fi

# 7. NVIDIA (опционально)
log "Шаг 7/8: Проверка видеокарты"
if lspci | grep -iq nvidia; then
    warn "Обнаружена видеокарта NVIDIA"
    read -rp "Установить akmod-nvidia? [y/N] " nvidia_confirm
    if [[ "$nvidia_confirm" =~ ^[Yy]$ ]]; then
        run sudo dnf install -y akmod-nvidia
        warn "После установки akmod-nvidia требуется перезагрузка и время на сборку модуля ядра (проверить: modinfo -F version nvidia)"
    fi
else
    log "Дискретная видеокарта NVIDIA не обнаружена, пропускаю (интегрированная графика — драйверы уже установлены системой)"
fi

# 8. Финальная проверка
log "Шаг 8/8: Проверка результата"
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
    echo "--- vainfo ---"
    vainfo 2>&1 || true
    echo
    echo "--- fwupdmgr get-devices ---"
    fwupdmgr get-devices 2>&1 || true
} | tee -a "$LOG_FILE"

log "Готово. Полный лог сохранён в: ${LOG_FILE}"
warn "Рекомендуется перезагрузить систему, особенно если устанавливались akmod-nvidia или обновления прошивок."

echo
echo "Для теста кодирования видео вручную:"
echo "  ffmpeg -f lavfi -i testsrc=duration=5:size=1280x720:rate=30 -c:v libx264 test.mp4"
echo "  ffplay test.mp4"

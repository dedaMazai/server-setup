#!/usr/bin/env bash
# Настроить новый сервер одной командой. Запускать с ital или с Мака (совместимо с bash 3.2).
# Подробности: README.md
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
. "$ROOT/config.env"

usage() {
  cat <<EOF
Использование:
  ./setup-server.sh [опции] [user@]IP

  user@IP            как зайти на сервер сейчас (обычно root@IP, пароль спросит один раз).
                     Для повторного прогона уже настроенного сервера: dev@IP

Опции:
  --name NAME        имя сервера (Host в ~/.ssh/config, git-ключ dev@NAME). Обязательно.
  --proxy IP:PORT:USER:PASS
                     весь исходящий трафик через SOCKS5. Можно задать в \$SETUP_PROXY
                     или --proxy ask (спросит, не показывая на экране). Без него — напрямую.
  --vpn-direct       VPN-клиенты выходят мимо прокси, как на ital (по умолчанию тоже через прокси)
  --xray             поставить ещё Xray (VLESS Reality, 443/tcp)
  --no-amnezia       без VPN Amnezia
  --tz ZONE          часовой пояс (по умолчанию из config.env: $TIMEZONE)
  --panel-port N     локальный порт для туннеля к панели wg-easy (по умолчанию $PANEL_LOCAL_PORT)
  --ssh-config       дописать Host NAME и NAME-panel в ~/.ssh/config этой машины
  --no-upgrade       не обновлять пакеты системы
  --no-reboot        не перезагружать, даже если обновилось ядро
  --keep-ubuntu      не удалять пользователя ubuntu от cloud-init
EOF
}

NAME="" TARGET="" PROXY="${SETUP_PROXY:-}" XRAY=0 AMNEZIA=1 DO_UPGRADE=1 REBOOT=1 ROLLBACK=1
VPN_VIA_PROXY=1 KEEP_UBUNTU=0 ADD_SSH_CONFIG=0
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME=$2; shift 2 ;;
    --proxy) PROXY=$2; shift 2 ;;
    --vpn-direct) VPN_VIA_PROXY=0; shift ;;
    --xray) XRAY=1; shift ;;
    --no-amnezia) AMNEZIA=0; shift ;;
    --tz) TIMEZONE=$2; shift 2 ;;
    --panel-port) PANEL_LOCAL_PORT=$2; shift 2 ;;
    --ssh-config) ADD_SSH_CONFIG=1; shift ;;
    --no-upgrade) DO_UPGRADE=0; shift ;;
    --no-reboot) REBOOT=0; shift ;;
    --keep-ubuntu) KEEP_UBUNTU=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Неизвестная опция: $1" >&2; usage; exit 2 ;;
    *) TARGET=$1; shift ;;
  esac
done
[ -n "$TARGET" ] && [ -n "$NAME" ] || { usage; exit 2; }
case "$TARGET" in *@*) ;; *) TARGET="root@$TARGET" ;; esac
HOST=${TARGET#*@}
if [ "$PROXY" = ask ]; then
  read -rsp "Прокси IP:PORT:USER:PASS: " PROXY; echo
fi

if [[ "$HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then PUBLIC_IP=$HOST
else PUBLIC_IP=$(python3 -c 'import socket,sys; print(socket.gethostbyname(sys.argv[1]))' "$HOST"); fi

mkdir -p "$ROOT/logs"
LOG="$ROOT/logs/$NAME-$(date +%Y%m%d-%H%M).log"
say()  { printf '\033[1;35m>> %s\033[0m\n' "$*" | tee -a "$LOG"; }
die()  { printf '\033[31mОШИБКА: %s\033[0m\n' "$*" | tee -a "$LOG" >&2; exit 1; }

CTL="/tmp/ss-$$-ctl"
SSHO=(-o ControlPath="$CTL" -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ConnectTimeout=20)
DEVO=(-o ControlPath=none -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20)
DEV="$DEV_USER@$HOST"
PAYLOAD=""
cleanup() {
  # убрать с сервера временные файлы (в vars.env пароль прокси), если соединение ещё живо
  ssh -o ControlPath="$CTL" -o BatchMode=yes "$TARGET" 'rm -rf /tmp/server-setup' >/dev/null 2>&1 || true
  ssh -o ControlPath="$CTL" -O exit "$TARGET" >/dev/null 2>&1 || true
  [ -n "$PAYLOAD" ] && rm -rf "$PAYLOAD"
  return 0
}
trap cleanup EXIT

R()  { ssh "${SSHO[@]}" "$TARGET" "$@"; }
RT() { ssh -t "${SSHO[@]}" "$TARGET" "$@"; }
D()  { ssh "${DEVO[@]}" "$DEV" "$@"; }
dev_login_ok() {
  ssh "${DEVO[@]}" -o BatchMode=yes "$DEV" 'sudo -n true' 2>/dev/null && return 0
  # ключ с паролем без агента: одна попытка в интерактиве
  [ -t 0 ] && ssh "${DEVO[@]}" "$DEV" 'sudo -n true'
}

# ---------------------------------------------------------------- подключение
say "Подключаюсь к $TARGET"
if ! ssh "${SSHO[@]}" -o ControlMaster=yes -o ControlPersist=90m -fN "$TARGET"; then
  echo "Если выше «REMOTE HOST IDENTIFICATION HAS CHANGED» после переустановки сервера:" >&2
  echo "  ssh-keygen -R $HOST    и запустите заново" >&2
  die "не удалось подключиться к $TARGET"
fi
SUDO=""; [ "$(R id -u)" = 0 ] || SUDO="sudo"
CLIENT_IP=$(R 'echo ${SSH_CLIENT%% *}')
say "Ключ хоста: $(R 'ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub' | awk '{print $2}')  (можно сверить в веб-консоли хостинга)"

# ---------------------------------------------------------------- файлы для сервера
PAYLOAD=$(mktemp -d)
cp -R "$ROOT/remote/." "$PAYLOAD/"
{
  cat "$ROOT/keys/authorized_keys"
  ssh-add -L 2>/dev/null || true
  cat ~/.ssh/id_*.pub 2>/dev/null || true
} | awk 'NF>=2 && $1 ~ /^(ssh-|ecdsa-|sk-)/ && !seen[$2]++' > "$PAYLOAD/authorized_keys"
cp "$ROOT/keys/git_known_hosts" "$PAYLOAD/git_known_hosts"
(
  umask 077
  for v in NAME DEV_USER TIMEZONE SWAP_SIZE GIT_HOST GIT_NAME GIT_EMAIL F2B_IGNORE CLIENT_IP PUBLIC_IP \
           DO_UPGRADE AMNEZIA XRAY PROXY VPN_VIA_PROXY KEEP_UBUNTU ROLLBACK; do
    k=$v; [ "$v" = NAME ] && k=SERVER_NAME
    printf '%s=%q\n' "$k" "${!v}"
  done > "$PAYLOAD/vars.env"
)
COPYFILE_DISABLE=1 tar -C "$PAYLOAD" -czf - . | R 'rm -rf /tmp/server-setup && mkdir -m 700 /tmp/server-setup && tar -xzf - -C /tmp/server-setup 2>/dev/null'
rm -rf "$PAYLOAD"; PAYLOAD=""

# ---------------------------------------------------------------- установка
say "Установка (5–10 минут), лог: $LOG"
set +e
RT "$SUDO bash /tmp/server-setup/bootstrap.sh install" 2>&1 | tee -a "$LOG"
rc=${PIPESTATUS[0]}
set -e
R 'rm -rf /tmp/server-setup' || true      # там был пароль прокси (папка принадлежит тому, кто зашёл, sudo не нужен)
[ "$rc" = 0 ] || die "установка остановилась с ошибкой (код $rc), смотрите лог выше. Повторный запуск безопасен."

say "Проверяю вход под $DEV_USER по ключу"
dev_login_ok || die "не могу зайти как $DEV с ключом этой машины. SSH пока не закрыт: root-вход работает, разберитесь и запустите снова. (Если включался прокси, через 45 минут он сам выключится — запустите снова раньше.)"
D "sudo bash /opt/server-setup/bootstrap.sh confirm" | tee -a "$LOG"

say "Закрываю вход root и по паролю"
set +e
D "sudo bash /opt/server-setup/bootstrap.sh harden" 2>&1 | tee -a "$LOG"
hrc=${PIPESTATUS[0]}
set -e
if [ "$hrc" != 0 ] || ! dev_login_ok; then
  RT "$SUDO bash /opt/server-setup/bootstrap.sh unharden" | tee -a "$LOG"
  die "закрыть SSH не получилось (см. выше) — ограничения сняты, root-вход оставлен"
fi

if [ "$REBOOT" = 1 ] && R 'test -f /var/run/reboot-required'; then
  say "Перезагружаю сервер (обновилось ядро)"
  D 'sudo systemctl reboot' >/dev/null 2>&1 || true
  ssh -o ControlPath="$CTL" -O exit "$TARGET" >/dev/null 2>&1 || true
  sleep 20
  for i in $(seq 1 36); do dev_login_ok && break; sleep 5; done
  dev_login_ok || die "сервер не вернулся после перезагрузки за 3 минуты — проверьте в веб-консоли хостинга"
  sleep 10   # дать контейнерам и прокси подняться
fi

D "sudo bash /opt/server-setup/bootstrap.sh summary" 2>&1 | tee -a "$LOG"

SNIPPET="
Host $NAME
  HostName $PUBLIC_IP
  User $DEV_USER"
[ "$AMNEZIA" = 1 ] && SNIPPET="$SNIPPET

Host $NAME-panel
  HostName $PUBLIC_IP
  User $DEV_USER
  LocalForward $PANEL_LOCAL_PORT 127.0.0.1:51821"

if [ "$ADD_SSH_CONFIG" = 1 ]; then
  if grep -qE "^Host[[:space:]]+$NAME([[:space:]]|\$)" ~/.ssh/config 2>/dev/null; then
    say "В ~/.ssh/config уже есть Host $NAME — не трогаю"
  else
    [ -f ~/.ssh/config ] && cp ~/.ssh/config ~/.ssh/config.bak-"$(date +%Y%m%d-%H%M)"
    printf '%s\n' "$SNIPPET" >> ~/.ssh/config; chmod 600 ~/.ssh/config
    say "Добавил Host $NAME в ~/.ssh/config"
  fi
fi

cat <<EOF | tee -a "$LOG"

================================================================
Готово: $NAME ($PUBLIC_IP)

Для ~/.ssh/config на Маке:
$SNIPPET

Осталось руками:
  1. ssh $NAME → zellij -s work → claude → войти в аккаунт Anthropic
  2. в Claude Code: /mcp → авторизовать figma
  3. git-ключ выше добавить на ${GIT_HOST:-git-сервер} (GitLab → Preferences → SSH Keys)
EOF
if [ "$AMNEZIA" = 1 ]; then cat <<EOF | tee -a "$LOG"
  4. VPN: scp -r $NAME:amnezia-clients ~/Downloads/$NAME-vpn
     панель: ssh $NAME-panel → http://localhost:$PANEL_LOCAL_PORT (пароль: ssh $NAME sudo grep PASSWORD /opt/amnezia/wg-easy/panel.env)
EOF
fi

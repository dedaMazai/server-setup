#!/usr/bin/env bash
# Настройка сервера для удалённой разработки. Выполняется НА СЕРВЕРЕ от root,
# обычно его запускает setup-server.sh. Повторный запуск безопасен: готовые шаги
# пропускаются, VPN-контейнеры и ключи никогда не пересоздаются.
#
#   bootstrap.sh install   всё, кроме закрытия SSH
#   bootstrap.sh confirm   снять таймер отката прокси (SSH проверен)
#   bootstrap.sh harden    SSH: без root и паролей; удалить cloud-init пользователя ubuntu
#   bootstrap.sh unharden  откатить harden (если вход под dev сломался)
#   bootstrap.sh summary   итог: версии, IP, ключи, где лежат конфиги
set -Eeuo pipefail
trap 'echo "ОШИБКА: строка $LINENO: $BASH_COMMAND" >&2' ERR

HERE=$(cd "$(dirname "$0")" && pwd)
STATE_DIR=/opt/server-setup
STATE=$STATE_DIR/state.env
# vars.env приносит setup-server.sh (в нём может быть пароль прокси), state.env —
# сохранённые на сервере несекретные настройки прошлого запуска.
[ -r "$STATE" ] && . "$STATE"
[ -r "$HERE/vars.env" ] && . "$HERE/vars.env"

: "${SERVER_NAME:?SERVER_NAME не задан}"
DEV_USER=${DEV_USER:-dev}
TIMEZONE=${TIMEZONE:-Europe/Berlin}
SWAP_SIZE=${SWAP_SIZE:-4G}
GIT_HOST=${GIT_HOST:-}
GIT_NAME=${GIT_NAME:-}
GIT_EMAIL=${GIT_EMAIL:-}
F2B_IGNORE=${F2B_IGNORE:-}
CLIENT_IP=${CLIENT_IP:-}
PUBLIC_IP=${PUBLIC_IP:-}
DO_UPGRADE=${DO_UPGRADE:-1}
AMNEZIA=${AMNEZIA:-1}
XRAY=${XRAY:-0}
PROXY=${PROXY:-}                # IP:PORT:USER:PASS, пусто = без прокси
VPN_VIA_PROXY=${VPN_VIA_PROXY:-1}
KEEP_UBUNTU=${KEEP_UBUNTU:-0}
ROLLBACK=${ROLLBACK:-0}          # 1 = setup-server.sh подтвердит вход и снимет таймер отката

export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1
APT=(apt-get -y -q -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef)

log()  { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32m✓\033[0m %s\n' "$*"; }
skip() { printf '   · %s\n' "$*"; }
warn() { printf '   \033[33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[31mОШИБКА: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "запускать от root (sudo)"

dev_home() { getent passwd "$DEV_USER" | cut -d: -f6; }

# Команда от имени dev с nvm и ~/.local/bin в PATH.
as_dev() {
  sudo -u "$DEV_USER" -H bash -c 'export NVM_DIR="$HOME/.nvm"; [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"; export PATH="$HOME/.local/bin:$PATH"; cd ~; set -eo pipefail; '"$1"
}

# put_file SRC DST MODE OWNER:GROUP -> 0 если файл изменился, 1 если уже такой же
put_file() {
  local src=$1 dst=$2 mode=$3 own=$4
  if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
    chmod "$mode" "$dst"; chown "$own" "$dst"; return 1
  fi
  install -D -m "$mode" -o "${own%%:*}" -g "${own##*:}" "$src" "$dst"; return 0
}

# put_text DST MODE OWNER:GROUP <<< text
put_text() {
  local tmp rc=0; tmp=$(mktemp)
  cat > "$tmp"
  put_file "$tmp" "$1" "$2" "$3" || rc=$?
  rm -f "$tmp"; return $rc
}

apt_ready() { # дождаться, пока cloud-init/unattended-upgrades отпустят apt
  local i
  for i in $(seq 1 60); do
    fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock >/dev/null 2>&1 || return 0
    [ "$i" = 1 ] && skip "apt занят другим процессом, жду…"
    sleep 5
  done
}

ssh_unit() { systemctl list-unit-files ssh.service >/dev/null 2>&1 && echo ssh || echo sshd; }

# ---------------------------------------------------------------- этапы

stage_check() {
  log "Сервер"
  . /etc/os-release
  [[ "$ID" == ubuntu || "$ID" == debian || "${ID_LIKE:-}" == *debian* ]] || die "поддерживаются только Ubuntu/Debian, тут $PRETTY_NAME"
  ok "$PRETTY_NAME, $(uname -m), $(nproc) vCPU, $(free -h | awk '/^Mem:/{print $2}') RAM, диск $(df -h / | awk 'NR==2{print $2}')"
  [ -n "$PUBLIC_IP" ] || PUBLIC_IP=$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<NF;i++) if($i=="src") p=$(i+1)} END{print p}')
  ok "IP: $PUBLIC_IP, имя: $SERVER_NAME"
  local h; h=$(hostname)
  if ! getent hosts "$h" >/dev/null; then echo "127.0.1.1 $h" >> /etc/hosts; ok "добавил $h в /etc/hosts (sudo ругался бы)"; fi
}

stage_apt_base() {
  log "Пакеты для старта"
  apt_ready
  "${APT[@]}" update >/dev/null
  local pkgs=(curl jq ca-certificates)
  [ -n "$PROXY" ] && pkgs+=(redsocks ipset iptables)
  "${APT[@]}" install "${pkgs[@]}" >/dev/null
  ok "${pkgs[*]}"
}

stage_packages() {
  log "Пакеты"
  apt_ready
  "${APT[@]}" update >/dev/null
  if [ "$DO_UPGRADE" = 1 ]; then
    "${APT[@]}" full-upgrade >/dev/null; ok "система обновлена"
  else
    skip "обновление системы пропущено (--no-upgrade)"
  fi
  local pkgs=(git curl wget build-essential unzip htop jq ripgrep ca-certificates gnupg
              unattended-upgrades ufw fail2ban python3-systemd ipset qrencode python3 psmisc openssl)
  "${APT[@]}" install "${pkgs[@]}" >/dev/null
  ok "установлены: ${pkgs[*]}"
}

stage_system() {
  log "Система"
  if [ "$(timedatectl show -p Timezone --value)" != "$TIMEZONE" ]; then
    timedatectl set-timezone "$TIMEZONE"; ok "часовой пояс $TIMEZONE"
  else skip "часовой пояс уже $TIMEZONE"; fi

  if [ -n "$(swapon --show --noheadings)" ]; then
    skip "swap уже есть: $(swapon --show --noheadings | awk '{print $1, $3}' | tr '\n' ' ')"
  else
    [ -f /swapfile ] || fallocate -l "$SWAP_SIZE" /swapfile 2>/dev/null \
      || dd if=/dev/zero of=/swapfile bs=1M count=$(( ${SWAP_SIZE%G} * 1024 )) status=none
    chmod 600 /swapfile; mkswap /swapfile >/dev/null; swapon /swapfile
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    ok "swap $SWAP_SIZE"
  fi

  if put_text /etc/sysctl.d/99-dev.conf 644 root:root <<'EOF'
vm.swappiness=10
fs.inotify.max_user_watches=524288
fs.inotify.max_user_instances=512
EOF
  then sysctl -q --system; ok "sysctl: swappiness 10, inotify для hot reload"; else skip "sysctl уже настроен"; fi

  put_text /etc/apt/apt.conf.d/20auto-upgrades 644 root:root <<'EOF' || true
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  put_text /etc/apt/apt.conf.d/52unattended-no-reboot 644 root:root <<'EOF' || true
Unattended-Upgrade::Automatic-Reboot "false";
EOF
  ok "автообновления безопасности без автоперезагрузки"
}

stage_user() {
  log "Пользователь $DEV_USER"
  if id "$DEV_USER" >/dev/null 2>&1; then skip "уже есть"; else
    useradd -m -s /bin/bash "$DEV_USER"; ok "создан"; fi
  usermod -aG sudo "$DEV_USER"
  local tmp; tmp=$(mktemp)
  echo "$DEV_USER ALL=(ALL) NOPASSWD:ALL" > "$tmp"
  visudo -cf "$tmp" >/dev/null || die "sudoers не прошёл проверку"
  put_file "$tmp" "/etc/sudoers.d/$DEV_USER" 440 root:root && ok "sudo без пароля" || skip "sudo без пароля уже настроен"
  rm -f "$tmp"

  # authorized_keys: добавить недостающие ключи, существующие не трогать
  local home ak added=0 line key
  home=$(dev_home); ak=$home/.ssh/authorized_keys
  install -d -m 700 -o "$DEV_USER" -g "$DEV_USER" "$home/.ssh"
  touch "$ak"
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    key=$(awk '{print $2}' <<<"$line")
    grep -qF "$key" "$ak" || { echo "$line" >> "$ak"; added=$((added+1)); }
  done < "$HERE/authorized_keys"
  chown "$DEV_USER:$DEV_USER" "$ak"; chmod 600 "$ak"
  ok "ключей SSH: $(grep -c . "$ak") (добавлено $added): $(awk '{print $NF}' "$ak" | tr '\n' ' ')"
}

stage_firewall() {
  log "Файрвол и fail2ban"
  local port; port=$(sshd -T 2>/dev/null | awk '/^port /&&!p{p=$2} END{print p}'); port=${port:-22}
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw allow "$port/tcp" comment ssh >/dev/null
  if [[ "$(ufw status)" == *"Status: active"* ]]; then skip "ufw уже включён"
  else
    [[ "$(ufw show added)" == *"$port/tcp"* ]] || die "правило для SSH не добавилось, ufw не включаю"
    ufw --force enable >/dev/null; ok "ufw включён"
    # ufw включился после правил прокси — переставить их заново, чтобы порядок был как при загрузке
    if systemctl is-active -q transproxy; then systemctl restart transproxy; fi
  fi
  ok "снаружи открыт только SSH ($port/tcp). Docker обходит ufw: порты контейнеров публиковать на 127.0.0.1"

  # Ubuntu 24.04: sshd пишет в журнал от ssh.service, а стандартный jail ждёт sshd.service.
  # _COMM не фильтруем: в новых OpenSSH попытки входа пишет процесс sshd-session.
  local unit ign="" ip
  unit=$(ssh_unit)
  for ip in $F2B_IGNORE $CLIENT_IP; do [[ " $ign " == *" $ip "* ]] || ign="$ign $ip"; done
  if put_text /etc/fail2ban/jail.d/local.conf 644 root:root <<EOF
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1$ign
bantime = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
backend = systemd
journalmatch = _SYSTEMD_UNIT=$unit.service
EOF
  then systemctl enable -q fail2ban; systemctl restart fail2ban; ok "fail2ban: jail sshd ($unit.service), белый список:$ign"
  else systemctl enable -q --now fail2ban; skip "fail2ban уже настроен"; fi
}

stage_docker() {
  log "Docker"
  if command -v docker >/dev/null; then skip "уже стоит: $(docker --version)"
  else
    . /etc/os-release
    local distro=$ID; [[ "$ID" == ubuntu || "$ID" == debian ]] || distro=ubuntu
    install -d -m 755 /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/$distro/gpg" -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$distro ${UBUNTU_CODENAME:-$VERSION_CODENAME} stable" \
      > /etc/apt/sources.list.d/docker.list
    apt_ready; "${APT[@]}" update >/dev/null
    "${APT[@]}" install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
    ok "установлен $(docker --version)"
  fi
  local cur new
  cur=$( [ -s /etc/docker/daemon.json ] && cat /etc/docker/daemon.json || echo '{}')
  new=$(jq '. + {"log-driver":"json-file","log-opts":{"max-size":"10m","max-file":"3"}}' <<<"$cur")
  if [ "$(jq -S . <<<"$cur")" != "$(jq -S . <<<"$new")" ]; then
    install -d /etc/docker; echo "$new" > /etc/docker/daemon.json
    systemctl restart docker; ok "логи контейнеров ограничены: 10m × 3"
  else skip "лимит логов уже настроен"; fi
  systemctl enable -q --now docker
  usermod -aG docker "$DEV_USER"; ok "$DEV_USER в группе docker"
  if systemctl is-enabled -q transproxy 2>/dev/null; then
    systemctl restart transproxy-bypass 2>/dev/null || true   # нужен запущенный docker
  fi
}

stage_devtools() {
  log "Инструменты разработки ($DEV_USER)"
  if as_dev '[ -s "$NVM_DIR/nvm.sh" ]'; then skip "nvm уже стоит"
  else
    as_dev 'v=$(curl -fsSL https://api.github.com/repos/nvm-sh/nvm/releases/latest | jq -r .tag_name || true)
            case "$v" in v[0-9]*) ;; *) v=master ;; esac
            curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/$v/install.sh" | PROFILE=~/.bashrc bash >/dev/null 2>&1'
    as_dev '[ -s "$NVM_DIR/nvm.sh" ]' || die "nvm не установился"
    ok "nvm"
  fi
  if as_dev '[ "$(nvm version default 2>/dev/null)" != "N/A" ] && command -v node >/dev/null'; then
    skip "Node уже стоит: $(as_dev 'node -v')"
  else
    as_dev 'set +e; nvm install --lts >/dev/null 2>&1; nvm alias default "lts/*" >/dev/null'
    as_dev 'command -v node >/dev/null' || die "Node не установился"
    ok "Node $(as_dev 'node -v')"
  fi
  if as_dev 'command -v corepack >/dev/null || npm i -g corepack@latest >/dev/null 2>&1; corepack enable'
  then ok "corepack (pnpm/yarn)"; else warn "corepack не включился (не критично)"; fi

  if as_dev '[ -x ~/.local/bin/uv ]'; then skip "uv уже стоит"
  else as_dev 'curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1' || die "uv не установился"; ok "$(as_dev 'uv --version')"; fi

  if command -v zellij >/dev/null; then skip "zellij уже стоит"
  else
    local t; t=$(mktemp -d)
    if curl -fsSL -o "$t/z.tgz" "https://github.com/zellij-org/zellij/releases/latest/download/zellij-$(uname -m)-unknown-linux-musl.tar.gz" \
       && tar -xzf "$t/z.tgz" -C "$t" && install -m 755 "$t/zellij" /usr/local/bin/zellij
    then ok "$(zellij --version)"; else warn "zellij не установился (не критично)"; fi
    rm -rf "$t"
  fi

  log "Claude Code"
  if as_dev '[ -x ~/.local/bin/claude ]'; then skip "уже стоит: $(as_dev 'claude --version' 2>/dev/null)"
  else as_dev 'curl -fsSL https://claude.ai/install.sh | bash >/dev/null 2>&1' || die "Claude Code не установился"; ok "$(as_dev 'claude --version')"; fi
  as_dev 'grep -q "\.local/bin" ~/.bashrc || echo "export PATH=\"\$HOME/.local/bin:\$PATH\"" >> ~/.bashrc
          grep -q "alias cc=" ~/.bashrc || echo "alias cc=\"claude --dangerously-skip-permissions\"" >> ~/.bashrc
          mkdir -p ~/.claude; f=~/.claude/settings.json; [ -s $f ] || echo "{}" > $f
          jq ".permissions.defaultMode=\"bypassPermissions\"" $f > $f.tmp && mv $f.tmp $f'
  ok "settings.json: bypassPermissions, алиас cc"
  if as_dev 'have() { [ -f ~/.claude.json ] && jq -e --arg n "$1" ".mcpServers[\$n]" ~/.claude.json >/dev/null; }
          have figma    || claude mcp add -s user --transport http figma https://mcp.figma.com/mcp >/dev/null
          have context7 || claude mcp add -s user --transport http context7 https://mcp.context7.com/mcp >/dev/null
          have playwright || claude mcp add -s user playwright -- npx @playwright/mcp@latest --headless >/dev/null'
  then ok "MCP: figma, context7, playwright"; else warn "MCP добавились не все (claude mcp list), не критично"; fi
  if as_dev 'ls -d ~/.cache/ms-playwright/chromium-* >/dev/null 2>&1'; then skip "Playwright Chromium уже стоит"
  else
    apt_ready
    if as_dev 'npx -y playwright install --with-deps chromium >/dev/null 2>&1'
    then ok "Playwright Chromium (headless)"; else warn "Playwright Chromium не установился (не критично): npx playwright install --with-deps chromium"; fi
  fi
}

stage_git() {
  log "Git"
  as_dev "[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -C '$DEV_USER@$SERVER_NAME' -f ~/.ssh/id_ed25519"
  if [ -n "$GIT_NAME" ];  then as_dev "git config --global user.name $(printf %q "$GIT_NAME")"; fi
  if [ -n "$GIT_EMAIL" ]; then as_dev "git config --global user.email $(printf %q "$GIT_EMAIL")"; fi
  as_dev 'git config --global init.defaultBranch main'
  if [ -n "$GIT_HOST" ]; then
    as_dev "git config --global url.'git@$GIT_HOST:'.insteadOf 'https://$GIT_HOST/'"
    if [ -s "$HERE/git_known_hosts" ]; then
      local line
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        as_dev "grep -qF '$(awk '{print $3}' <<<"$line")' ~/.ssh/known_hosts 2>/dev/null || echo '$line' >> ~/.ssh/known_hosts"
      done < "$HERE/git_known_hosts"
    fi
  fi
  as_dev 'mkdir -p ~/projects'
  ok "ключ $(as_dev 'awk "{print \$NF}" ~/.ssh/id_ed25519.pub'), ~/projects, git: ${GIT_NAME:-?} <${GIT_EMAIL:-?}>"
}

# ---------------------------------------------------------------- Amnezia

rand_h() { echo $(( ($(od -An -N4 -tu4 /dev/urandom) % 2147483000) + 5 )); }
exists() { docker container inspect "$1" >/dev/null 2>&1; }

stage_amnezia() {
  log "Amnezia VPN"
  install -d -m 755 /opt/amnezia
  local d
  for d in amnezia-awg2 amnezia-xray; do
    install -d -m 755 "/opt/amnezia/$d"
    put_file "$HERE/files/amnezia/$d/Dockerfile" "/opt/amnezia/$d/Dockerfile" 644 root:root || true
    put_file "$HERE/files/amnezia/$d/start.sh"   "/opt/amnezia/$d/start.sh"   755 root:root || true
  done
  install -d -m 700 /opt/amnezia/backup
  local home clients; home=$(dev_home); clients=$home/amnezia-clients
  install -d -m 700 -o "$DEV_USER" -g "$DEV_USER" "$clients"

  # --- AmneziaWG 2 (UDP 44837), ключи внутри контейнера, копия в /opt/amnezia/backup/awg
  if exists amnezia-awg2; then skip "amnezia-awg2 уже есть, не трогаю"
  else
    docker image inspect amnezia-awg2 >/dev/null 2>&1 || docker build -q -t amnezia-awg2 /opt/amnezia/amnezia-awg2 >/dev/null
    rm -rf /root/.server-setup-awg.*            # остатки прерванного запуска (там были ключи)
    local t; t=$(mktemp -d /root/.server-setup-awg.XXXXXX); chmod 700 "$t"; mkdir "$t/awg"
    awg_gen() { docker run --rm --entrypoint awg amnezia-awg2 "$1" </dev/null; }
    awg_pub() { docker run --rm -i --entrypoint awg amnezia-awg2 pubkey < "$1"; }
    awg_gen genkey > "$t/awg/wireguard_server_private_key.key"
    awg_pub "$t/awg/wireguard_server_private_key.key" > "$t/awg/wireguard_server_public_key.key"
    awg_gen genpsk > "$t/awg/wireguard_psk.key"
    awg_gen genpsk > "$t/awg/header_protection.key"
    awg_gen genkey > "$t/awg/client1_private.key"
    awg_pub "$t/awg/client1_private.key" > "$t/awg/client1_public.key"
    local obf; obf="Jc = 4
Jmin = 10
Jmax = 50
S1 = 12
S2 = 12
S3 = 12
S4 = 12
H1 = 1
H2 = 2
H3 = 3
H4 = 4
HeaderProtectionKey = $(cat "$t/awg/header_protection.key")"
    cat > "$t/awg/awg0.conf" <<EOF
[Interface]
PrivateKey = $(cat "$t/awg/wireguard_server_private_key.key")
Address = 10.8.1.0/24
ListenPort = 44837
$obf
RekeyAfterTime = 100-120
RekeyTimeout = 3-7
RejectAfterTime = 150-180
KeepaliveTimeout = 5-15
MaxHandshakeAttempts = 15-20
RandomTrailers = on
DisableCookies = on

[Peer]
PublicKey = $(cat "$t/awg/client1_public.key")
PresharedKey = $(cat "$t/awg/wireguard_psk.key")
AllowedIPs = 10.8.1.1/32
EOF
    cat > "$t/awg/client1.conf" <<EOF
[Interface]
PrivateKey = $(cat "$t/awg/client1_private.key")
Address = 10.8.1.1/32
DNS = 1.1.1.1, 1.0.0.1
$obf
RandomTrailers = on

[Peer]
PublicKey = $(cat "$t/awg/wireguard_server_public_key.key")
PresharedKey = $(cat "$t/awg/wireguard_psk.key")
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = $PUBLIC_IP:44837
PersistentKeepalive = 25
EOF
    chmod 600 "$t/awg/"*
    docker create --name amnezia-awg2 --restart always --cap-add NET_ADMIN --device /dev/net/tun \
      --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.conf.all.src_valid_mark=1 \
      -p 44837:44837/udp amnezia-awg2 >/dev/null
    docker cp -q "$t/awg" amnezia-awg2:/opt/amnezia/ 2>/dev/null || docker cp "$t/awg" amnezia-awg2:/opt/amnezia/ >/dev/null
    docker start amnezia-awg2 >/dev/null
    install -m 600 -o "$DEV_USER" -g "$DEV_USER" "$t/awg/client1.conf" "$clients/$SERVER_NAME-awg2.conf"
    rm -rf "$t"; unset -f awg_gen awg_pub
    ok "amnezia-awg2 запущен (44837/udp), клиент: ~/amnezia-clients/$SERVER_NAME-awg2.conf"
  fi
  rm -rf /opt/amnezia/backup/awg
  docker cp amnezia-awg2:/opt/amnezia/awg /opt/amnezia/backup/ >/dev/null 2>&1 && chmod -R go-rwx /opt/amnezia/backup \
    && ok "копия ключей AWG: /opt/amnezia/backup/awg" || warn "не удалось скопировать ключи AWG"

  # --- Xray VLESS Reality (TCP 443), только с --xray
  if [ "$XRAY" = 1 ] && [ "$(uname -m)" != x86_64 ]; then warn "Xray пропущен: образ собирается только для x86_64"
  elif [ "$XRAY" = 1 ]; then
    if exists amnezia-xray; then skip "amnezia-xray уже есть, не трогаю"
    else
      docker image inspect amnezia-xray >/dev/null 2>&1 || docker build -q -t amnezia-xray /opt/amnezia/amnezia-xray >/dev/null
      docker volume create amnezia-xray-data >/dev/null
      local v kp priv pub uuid sid
      v=$(docker volume inspect -f '{{.Mountpoint}}' amnezia-xray-data)
      if [ ! -s "$v/server.json" ]; then
        kp=$(docker run --rm --entrypoint xray amnezia-xray x25519 </dev/null)
        priv=$(awk -F': ' 'tolower($1) ~ /^private ?key/{print $2}' <<<"$kp")
        pub=$(awk -F': ' 'tolower($1) ~ /public ?key/{print $2}' <<<"$kp")
        uuid=$(docker run --rm --entrypoint xray amnezia-xray uuid </dev/null)
        sid=$(openssl rand -hex 8)
        [ -n "$priv" ] && [ -n "$pub" ] || die "не разобрал вывод xray x25519"
        ( umask 077
          echo "$priv" > "$v/xray_private.key"; echo "$pub" > "$v/xray_public.key"
          echo "$uuid" > "$v/xray_uuid.key";    echo "$sid" > "$v/xray_short_id.key"
          jq -n --arg id "$uuid" --arg pk "$priv" --arg sid "$sid" '{
            log:{loglevel:"none"},
            inbounds:[{port:443,protocol:"vless",
              settings:{clients:[{id:$id,flow:"xtls-rprx-vision"}],decryption:"none"},
              streamSettings:{network:"tcp",security:"reality",realitySettings:{
                dest:"www.googletagmanager.com:443",serverNames:["www.googletagmanager.com"],
                privateKey:$pk,shortIds:[$sid]}}}],
            outbounds:[{protocol:"freedom",tag:"direct"},{protocol:"blackhole",tag:"block"}],
            routing:{domainStrategy:"IPIfNonMatch",rules:[
              {type:"field",ip:["10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.168.0.0/16"],outboundTag:"block"},
              {type:"field",port:"25",outboundTag:"block"}]}}' > "$v/server.json" )
      fi
      docker run -d --name amnezia-xray --restart always --cap-add NET_BIND_SERVICE \
        -p 443:443/tcp -v amnezia-xray-data:/opt/amnezia/xray amnezia-xray >/dev/null
      echo "vless://$(cat "$v/xray_uuid.key")@$PUBLIC_IP:443?type=tcp&security=reality&pbk=$(cat "$v/xray_public.key")&fp=chrome&sni=www.googletagmanager.com&sid=$(cat "$v/xray_short_id.key")&flow=xtls-rprx-vision#$SERVER_NAME-xray" \
        | install -m 600 -o "$DEV_USER" -g "$DEV_USER" /dev/stdin "$clients/$SERVER_NAME-xray.txt"
      install -d -m 700 /opt/amnezia/backup/xray; cp -a "$v/." /opt/amnezia/backup/xray/
      ok "amnezia-xray запущен (443/tcp), ссылка: ~/amnezia-clients/$SERVER_NAME-xray.txt"
    fi
  else skip "Xray не ставлю (нужен флаг --xray)"; fi

  # --- Панель wg-easy (UDP 47384, веб на 127.0.0.1:51821)
  if exists amnezia-wg-easy; then skip "amnezia-wg-easy уже есть, не трогаю"
  else
    install -d -m 700 /opt/amnezia/wg-easy /opt/amnezia/wg-easy/data
    docker network inspect amnezia-panel >/dev/null 2>&1 || docker network create amnezia-panel >/dev/null
    if [ ! -s /opt/amnezia/wg-easy/panel.env ]; then
      local up down pw
      pw=$(openssl rand -hex 16)
      up="iptables -t nat -A POSTROUTING -s 10.8.0.0/24 -o eth0 -j MASQUERADE; iptables -A INPUT -p udp -m udp --dport 47384 -j ACCEPT; iptables -I INPUT 1 -i wg0 -p tcp --dport 51821 -j DROP; iptables -I FORWARD 1 -i wg0 -d 10.0.0.0/8 -j DROP; iptables -I FORWARD 1 -i wg0 -d 100.64.0.0/10 -j DROP; iptables -I FORWARD 1 -i wg0 -d 169.254.0.0/16 -j DROP; iptables -I FORWARD 1 -i wg0 -d 172.16.0.0/12 -j DROP; iptables -I FORWARD 1 -i wg0 -d 192.168.0.0/16 -j DROP; iptables -I FORWARD 1 -i wg0 -p tcp --dport 25 -j DROP; iptables -A FORWARD -i wg0 -j ACCEPT; iptables -A FORWARD -o wg0 -j ACCEPT;"
      down=$(sed 's/ -A / -D /g; s/ -I \([A-Z]*\) 1 / -D \1 /g' <<<"$up")
      ( umask 077; cat > /opt/amnezia/wg-easy/panel.env <<EOF
LANGUAGE=ru
WG_HOST=$PUBLIC_IP
WG_PORT=47384
PORT=51821
WG_DEFAULT_DNS=1.1.1.1
WG_MTU=1280
JC=6
JMIN=50
JMAX=1000
S1=41
S2=120
H1=$(rand_h)
H2=$(rand_h)
H3=$(rand_h)
H4=$(rand_h)
PASSWORD=$pw
WG_POST_UP=$up
WG_POST_DOWN=$down
EOF
      )
    fi
    docker image inspect ghcr.io/spcfox/amnezia-wg-easy >/dev/null 2>&1 || docker pull -q ghcr.io/spcfox/amnezia-wg-easy >/dev/null
    docker run -d --name amnezia-wg-easy --restart unless-stopped --network amnezia-panel \
      --env-file /opt/amnezia/wg-easy/panel.env --cap-add NET_ADMIN --device /dev/net/tun \
      --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.conf.all.src_valid_mark=1 \
      -v /opt/amnezia/wg-easy/data:/etc/wireguard \
      -p 47384:47384/udp -p 127.0.0.1:51821:51821/tcp ghcr.io/spcfox/amnezia-wg-easy >/dev/null
    ok "панель wg-easy запущена (47384/udp, веб 127.0.0.1:51821)"
  fi
}

# ---------------------------------------------------------------- прокси

stage_proxy() {
  log "Прокси: весь исходящий трафик через SOCKS5"
  local pip pport puser ppass
  IFS=: read -r pip pport puser ppass <<<"$PROXY"
  [ -n "$pip" ] && [ -n "$pport" ] || die "--proxy: нужен формат IP:PORT:USER:PASS"
  local egress
  # пароль передаём curl через stdin (-K -), чтобы его не было видно в ps;
  # от имени redsocks — чтобы проверка шла прямо к прокси, даже если transproxy уже включён
  egress=$(printf 'proxy = "socks5h://%s:%s"\n%s\n' "$pip" "$pport" "${puser:+proxy-user = \"$puser:$ppass\"}" \
    | runuser -u redsocks -- curl -s -m 20 -K - https://api.ipify.org 2>/dev/null || true)
  if [ -z "$egress" ]; then
    warn "прокси $pip:$pport не отвечает — этап пропущен, трафик идёт напрямую"; return 0
  fi
  ok "прокси работает, внешний IP через него: $egress"

  local changed=0 f
  put_file "$HERE/files/transproxy" /usr/local/sbin/transproxy 755 root:root && changed=1
  for f in transproxy.service transproxy-bypass.service transproxy-domains.service transproxy-domains.timer; do
    put_file "$HERE/files/systemd/$f" "/etc/systemd/system/$f" 644 root:root && changed=1
  done
  put_file "$HERE/files/systemd/redsocks-override.conf" /etc/systemd/system/redsocks.service.d/override.conf 644 root:root && changed=1

  local bypass="'^\$'" vpnnote="VPN-клиенты тоже выходят через прокси"
  [ "$VPN_VIA_PROXY" = 1 ] || { bypass="'^amnezia'"; vpnnote="VPN-клиенты выходят напрямую"; }
  put_text /etc/default/transproxy 644 root:root <<EOF && changed=1
# Настройки /usr/local/sbin/transproxy (создано server-setup). После правки: sudo systemctl restart transproxy
PROXY_IP=$pip
TCP_PORT=12345            # redsocks (TCP, REDIRECT)
UDP_PORT=12346            # redudp (UDP, TPROXY)
MARK=0x1
MARK_MASK=0xff
RT_TABLE=100
RULE_PRIO=100
DOCKER_IFACES="docker0 br-+"
# Контейнеры (regex по имени), которые идут НАПРЯМУЮ. '^\$' = никто ($vpnnote), '^amnezia' = VPN напрямую
BYPASS_CONTAINERS=$bypass
# Доп. сети и домены напрямую (через пробел)
EXTRA_DIRECT_NETS=""
DIRECT_DOMAINS=""
# UDP-порты напрямую: только DHCP (NTP тоже через прокси)
DIRECT_UDP_PORTS=67,68
# Подсеть хостинга тоже через прокси
LINK_NETS_DIRECT=no
# Исходящий ping в интернет запрещён: через SOCKS5 его не провести, а напрямую он выдал бы IP
BLOCK_ICMP=yes
EOF
  local rs_changed=0
  put_text /etc/redsocks.conf 640 root:redsocks <<EOF && { changed=1; rs_changed=1; }
// Прозрачное проксирование всего исходящего трафика через SOCKS5 (создано server-setup).
// Правила iptables: /usr/local/sbin/transproxy (сервис transproxy.service)
base {
	log_debug = off;
	log_info = off;
	log = stderr;
	daemon = off;
	redirector = iptables;
}

redsocks {
	local_ip = 0.0.0.0;
	local_port = 12345;
	ip = $pip;
	port = $pport;
	type = socks5;
	login = "$puser";
	password = "$ppass";
}

redudp {
	local_ip = 127.0.0.1;
	local_port = 12346;
	ip = $pip;
	port = $pport;
	login = "$puser";
	password = "$ppass";
	udp_timeout = 30;
	udp_timeout_stream = 180;
}
EOF
  # IPv6 transproxy не проксирует: если у сервера есть публичный IPv6, выключаем его, чтобы не было утечки
  if [[ "$(ip -6 addr show scope global)" == *inet6* ]]; then
    put_text /etc/sysctl.d/99-proxy-no-ipv6.conf 644 root:root <<'EOF' || true
net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1
EOF
    sysctl -q --system; warn "у сервера был публичный IPv6 — выключен (прокси работает только с IPv4)"
  fi

  systemctl daemon-reload
  /usr/sbin/redsocks -t -c /etc/redsocks.conf >/dev/null || die "redsocks.conf с ошибкой"
  systemctl enable -q redsocks transproxy transproxy-bypass transproxy-domains.timer
  if [ "$changed" = 1 ] || ! systemctl is-active -q transproxy; then
    if [ "$ROLLBACK" = 1 ]; then
      # страховка: если setup-server.sh не подтвердит вход по SSH (сразу после установки), через 45 минут прокси выключится
      systemctl stop server-setup-rollback.timer 2>/dev/null || true
      systemctl reset-failed server-setup-rollback.timer server-setup-rollback.service 2>/dev/null || true
      systemd-run -q --on-active=2700 --unit=server-setup-rollback /usr/bin/systemctl stop transproxy \
        || warn "не удалось поставить таймер отката (не критично)"
    fi
    if [ "$rs_changed" = 1 ]; then systemctl restart redsocks; else systemctl start redsocks; fi
    systemctl restart transproxy
    ok "transproxy включён"
  else
    systemctl start redsocks transproxy
    skip "transproxy уже настроен так же"
  fi
  systemctl is-active -q transproxy || die "transproxy не запустился: systemctl status transproxy"
  if systemctl is-active -q docker; then systemctl restart transproxy-bypass; fi
  systemctl start transproxy-domains.timer
  sleep 2
  ok "внешний IP сервера: $(curl -s -m 20 https://api.ipify.org || echo '?')"
}

# ---------------------------------------------------------------- CLAUDE.md

stage_claude_md() {
  log "CLAUDE.md"
  local home f; home=$(dev_home); f=$home/CLAUDE.md
  if [ -s "$f" ]; then skip "~/CLAUDE.md уже есть, не перезаписываю"; return 0; fi
  local ram swap disk
  ram=$(free -g | awk '/^Mem:/{print $2+1}'); swap=$(free -g | awk '/^Swap:/{print $2}'); disk=$(df -BG / | awk 'NR==2{print $2+0}')
  {
    cat <<EOF
# Сервер $SERVER_NAME: правила работы

Ресурсы: $(nproc) vCPU, ${ram} ГБ RAM, ${swap} ГБ swap, ${disk} ГБ диск.

## Ресурсы
- Держать запущенным один проект, ненужные контейнеры останавливать.
- Периодически выполнять \`docker system prune\` (без \`-a\` и \`--volumes\`).
- Не запускать параллельно тяжёлые сборки.

## Сеть
- Порты контейнеров публиковать только как \`127.0.0.1:PORT:PORT\`, не на \`0.0.0.0\`: Docker обходит ufw.
- Снаружи открыт только SSH (ufw + fail2ban)$( [ "$AMNEZIA" = 1 ] && echo " и порты VPN из раздела ниже (их открывает Docker)").
- Dev-серверы запускать на \`127.0.0.1\` и открывать с устройств через SSH-туннель (\`ssh -L\`).
EOF
    if [ "$AMNEZIA" = 1 ]; then
      local xr=""; [ "$XRAY" = 1 ] && xr=", \`amnezia-xray\` (TCP 443), том \`amnezia-xray-data\`"
      cat <<EOF

## VPN на этом же сервере: не трогать
- Контейнеры \`amnezia-awg2\` (UDP 44837)$xr, \`amnezia-wg-easy\` (UDP 47384, веб-панель на 127.0.0.1:51821), данные панели в \`/opt/amnezia/wg-easy\`.
- Не останавливать, не пересоздавать и не удалять их: ключи AWG лежат внутри контейнера (копия в \`/opt/amnezia/backup\`), при удалении выданные конфиги перестанут работать.
EOF
    fi
    cat <<EOF

## Проекты и git
- Проекты лежат в \`~/projects\`.
- Коммитить часто, пушить на \`${GIT_HOST:-git-сервер}\`.
EOF
    if [ -n "$PROXY" ]; then
      cat <<EOF

## Прокси: весь исходящий трафик через SOCKS5
- \`redsocks\` + \`/usr/local/sbin/transproxy\` (iptables REDIRECT/TPROXY). Сервисы \`redsocks\`, \`transproxy\`, \`transproxy-bypass\`, \`transproxy-domains.timer\`.
- Настройки: \`/etc/default/transproxy\` (исключения), \`/etc/redsocks.conf\` (адрес и логин прокси).
- Напрямую только: сам прокси, локальные/Docker-сети, DHCP, ответы на входящие соединения (SSH, VPN). Исходящий ping в интернет запрещён.
- VPN-клиенты: $( [ "$VPN_VIA_PROXY" = 1 ] && echo "тоже через прокси (если прокси упал, VPN подключается, но интернета в нём нет)" || echo "напрямую, мимо прокси").
- Если прокси упал, SSH работает, пропадает только исходящий интернет. Выключить: \`sudo systemctl stop transproxy\`, включить: \`sudo systemctl start transproxy\`, статус: \`sudo transproxy status\`.
EOF
    fi
  } | install -m 644 -o "$DEV_USER" -g "$DEV_USER" /dev/stdin "$f"
  ok "~/CLAUDE.md создан"
}

# ---------------------------------------------------------------- SSH

harden() {
  log "SSH: вход только по ключу, без root"
  local f=/etc/ssh/sshd_config.d/00-hardening.conf unit; unit=$(ssh_unit)
  if put_text "$f" 644 root:root <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF
  then
    sshd -t || { rm -f "$f"; die "sshd -t не прошёл, изменения отменены"; }
    systemctl reload "$unit" 2>/dev/null || systemctl restart "$unit"
  fi
  # проверяем итоговые значения: если sshd_config не подключает sshd_config.d или
  # другой файл перебивает настройки — сообщить, а не делать вид, что закрыто
  local eff; eff=$'\n'$(sshd -T 2>/dev/null)
  if [[ "$eff" == *$'\npermitrootlogin no'* && "$eff" == *$'\npasswordauthentication no'* && "$eff" == *$'\nkbdinteractiveauthentication no'* ]]; then
    ok "root и пароли по SSH отключены (проверено sshd -T)"
  else
    die "sshd не применил ограничения (проверьте Include в /etc/ssh/sshd_config): $(grep -E '^(permitrootlogin|passwordauthentication|kbdinteractiveauthentication) ' <<<"$eff" | tr '\n' ' ')"
  fi

  if [ "$KEEP_UBUNTU" != 1 ] && [ "$DEV_USER" != ubuntu ] && id ubuntu >/dev/null 2>&1; then
    if pgrep -u ubuntu >/dev/null; then warn "пользователь ubuntu сейчас залогинен — не удаляю"
    else
      userdel -r ubuntu 2>/dev/null || userdel ubuntu
      [ -f /etc/sudoers.d/90-cloud-init-users ] && sed -i '/^ubuntu ALL=/d' /etc/sudoers.d/90-cloud-init-users
      ok "удалён пользователь ubuntu от cloud-init"
    fi
  fi
  if [ -d /etc/cloud/cloud.cfg.d ]; then
    put_text /etc/cloud/cloud.cfg.d/99-no-default-user.cfg 644 root:root <<<'users: []' && ok "cloud-init больше не создаёт ubuntu" || true
  fi
}

unharden() {
  rm -f /etc/ssh/sshd_config.d/00-hardening.conf
  systemctl reload "$(ssh_unit)" 2>/dev/null || systemctl restart "$(ssh_unit)"
  echo "SSH: ограничения сняты (root и пароли снова разрешены)"
}

confirm() {
  if systemctl stop server-setup-rollback.timer 2>/dev/null; then echo "таймер отката прокси снят"; fi
  return 0
}

summary() {
  local home; home=$(dev_home)
  log "Итог: $SERVER_NAME"
  printf '   %s: %s\n' \
    "ОС" "$(. /etc/os-release; echo "$PRETTY_NAME"), ядро $(uname -r)" \
    "Ресурсы" "$(nproc) vCPU, RAM $(free -h | awk '/^Mem:/{print $2}'), swap $(free -h | awk '/^Swap:/{print $2}'), свободно $(df -h / | awk 'NR==2{print $4}')" \
    "Часовой пояс" "$(timedatectl show -p Timezone --value)" \
    "Docker" "$(docker --version 2>/dev/null | cut -d, -f1)" \
    "Node" "$(as_dev 'node -v' 2>/dev/null)" \
    "uv" "$(as_dev 'uv --version' 2>/dev/null)" \
    "zellij" "$(zellij --version 2>/dev/null)" \
    "Claude Code" "$(as_dev 'claude --version' 2>/dev/null)" \
    "Внешний IP" "$(curl -s -m 15 https://api.ipify.org || echo '?')"
  echo
  echo "   Контейнеры:"; docker ps --format '{{.Names}}  {{.Status}}  {{.Ports}}' 2>/dev/null | sed 's/^/     /' || true
  echo
  echo "   Ключ хоста (сверить при первом входе):"
  ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | sed 's/^/     /'
  echo
  echo "   Git-ключ $DEV_USER (добавить на ${GIT_HOST:-git-сервер}):"
  sed 's/^/     /' "$home/.ssh/id_ed25519.pub"
  if [ -d "$home/amnezia-clients" ]; then
    echo; echo "   Клиентские конфиги VPN: ~/amnezia-clients/"; ls "$home/amnezia-clients" | sed 's/^/     /'
  fi
  [ -s /opt/amnezia/wg-easy/panel.env ] && echo "   Пароль панели: ssh $SERVER_NAME sudo grep PASSWORD /opt/amnezia/wg-easy/panel.env"
  [ -f /var/run/reboot-required ] && warn "нужна перезагрузка (обновилось ядро)"
  return 0
}

save_state() {
  install -d -m 755 "$STATE_DIR"
  # копия скрипта и файлов для повторных запусков; vars.env (с паролем прокси) не сохраняем
  [ "$HERE" = "$STATE_DIR" ] || tar -C "$HERE" --exclude=vars.env -cf - . | tar -C "$STATE_DIR" -xf -
  {
    printf '# несекретные настройки последнего запуска server-setup\n'
    for v in SERVER_NAME DEV_USER TIMEZONE GIT_HOST GIT_NAME GIT_EMAIL PUBLIC_IP AMNEZIA XRAY VPN_VIA_PROXY F2B_IGNORE; do
      printf '%s=%q\n' "$v" "${!v}"
    done
  } > "$STATE"
  chmod 644 "$STATE"
}

case "${1:-}" in
  install)
    stage_check; stage_apt_base
    # прокси включаем до всех загрузок: дальше всё (apt, Docker, npm, GitHub) идёт уже через него
    if [ -n "$PROXY" ]; then stage_proxy; else skip "без прокси"; fi
    stage_packages; stage_system; stage_user; stage_firewall; stage_docker
    stage_devtools; stage_git
    if [ "$AMNEZIA" = 1 ]; then stage_amnezia; else skip "Amnezia не ставлю (--no-amnezia)"; fi
    stage_claude_md
    save_state
    log "Установка закончена" ;;
  confirm)  confirm ;;
  harden)   harden ;;
  unharden) unharden ;;
  summary)  summary ;;
  *) echo "usage: $0 install|confirm|harden|unharden|summary" >&2; exit 2 ;;
esac

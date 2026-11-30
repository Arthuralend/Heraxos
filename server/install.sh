#!/bin/bash
# Установка Ahazang на Ubuntu/Debian.  Запуск из папки server:  sudo bash install.sh
# Настройки (необязательно):  DOMAIN=ahazang.klegal.ru  ADMIN_IPS="1.2.3.4 5.6.7.8"  sudo -E bash install.sh
# Перенос со старого сервера: положите архив /root/ahazang-data.tgz (см. README) до запуска.
# Порт 443 занят VPN (sing-box/Xray и т.п.):  VPN_BACKEND=127.0.0.1:4443 bash install.sh
#   — перед портом 443 встанет HAProxy: ahazang.klegal.ru → Ahazang (127.0.0.1:18443), остальное → VPN_BACKEND.
#   Сам VPN заранее переведите на VPN_BACKEND (см. README, раздел «Общий порт 443»).
# Порт 80 занят Caddy: сертификат получается через Caddy (папка /var/www/ahazang-acme), сайты Caddy не затрагиваются.
set -e
DOMAIN=${DOMAIN:-ahazang.klegal.ru}
if [ -n "$VPN_BACKEND" ]; then PORT=${PORT:-18443}; PROXY_PROTOCOL=1; else PORT=${PORT:-443}; fi
DIR=/opt/ahazang
SRC=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "Запустите от root: sudo bash install.sh"; exit 1; }

echo "== Адрес сервера"
IP=${IP:-$(getent ahostsv4 "$DOMAIN" | awk '{print $1; exit}')}
[ -n "$IP" ] || { echo "Домен $DOMAIN не найден в DNS. Добавьте A-запись на IP этого сервера и повторите."; exit 1; }
MYIPS=$(hostname -I 2>/dev/null || true)
echo "$DOMAIN → $IP"
# защита от запуска не на той машине: адрес домена должен быть адресом этого сервера
PUBIP=$(curl -s --max-time 5 https://api.ipify.org || true)
case " $MYIPS $PUBIP " in
  *" $IP "*) ;;
  *) if [ "$ALLOW_NAT" != 1 ]; then
       echo "СТОП: $DOMAIN указывает на $IP, а это сервер с адресами: $MYIPS ${PUBIP:+(внешний $PUBIP)}."
       echo "Похоже, вы не на том сервере. Зайдите на $IP (ssh root@$IP) и запустите скрипт там."
       echo "Ничего не изменено. (Если сервер действительно за NAT: ALLOW_NAT=1 sudo -E bash install.sh)"
       exit 1
     fi;;
esac

echo "== Пакеты"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl coturn certbot openssl >/dev/null
[ -n "$VPN_BACKEND" ] && apt-get install -y -qq haproxy >/dev/null
if ! command -v node >/dev/null || [ "$(node -v | cut -c2- | cut -d. -f1)" -lt 20 ]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null; apt-get install -y -qq nodejs >/dev/null
fi
echo "Node $(node -v)"

echo "== Проверка портов"
systemctl stop ahazang 2>/dev/null || true
# порт 80 может держать Caddy — тогда сертификат получим через него
CADDY80=0
if ss -lntp | grep -E "[:.]80\s" | grep -q '"caddy"'; then CADDY80=1; echo "Порт 80 у Caddy — сертификат получим через Caddy"; fi
CHECK="$PORT 3478 5349"; [ $CADDY80 = 1 ] || CHECK="80 $CHECK"
if [ -n "$VPN_BACKEND" ]; then
  # 443 должен быть свободен или уже у HAProxy (повторная установка)
  if ss -lntp | grep -E "[:.]443\s" | grep -qv '"haproxy"'; then
    echo "Порт 443 ещё занят — сначала переведите VPN на $VPN_BACKEND и перезапустите его:"; ss -lntp | grep -E "[:.]443\s"; exit 1
  fi
fi
for p in $CHECK; do
  if ss -lntup | grep -E "[:.]$p\s" | grep -qv '"turnserver"'; then echo "Порт $p занят другой программой:"; ss -lntup | grep -E "[:.]$p\s"; exit 1; fi
done
systemctl stop coturn 2>/dev/null || true

echo "== Файлы"
mkdir -p $DIR/data
cp -r "$SRC/server.js" "$SRC/package.json" "$SRC/public" $DIR/
cd $DIR && npm install --omit=dev --silent --no-audit --no-fund

echo "== Перенос данных со старого сервера"
if [ -f /root/ahazang-data.tgz ] && [ ! -f $DIR/data/db.json ]; then
  T=$(mktemp -d); tar xzf /root/ahazang-data.tgz -C "$T"
  [ -d "$T/data" ] && cp -a "$T/data/." $DIR/data/
  [ -f "$T/.env" ] && grep -E '^(VAPID_PUBLIC|VAPID_PRIVATE|ADMIN_PASSWORD|APNS_[A-Z_]+)=' "$T/.env" > $DIR/.env.migrated || true
  rm -rf "$T"
  echo "Перенесено: $(du -sh $DIR/data | cut -f1)"
else
  echo "Архива /root/ahazang-data.tgz нет (или данные уже есть) — пропускаю"
fi

echo "== SSL-сертификат для $DOMAIN"
if [ ! -f /etc/letsencrypt/live/$DOMAIN/fullchain.pem ]; then
  if [ $CADDY80 = 1 ]; then
    mkdir -p /var/www/ahazang-acme
    CF=/etc/caddy/Caddyfile
    if ! grep -q "http://$DOMAIN" $CF; then
      cp $CF $CF.bak-ahazang
      printf '\n# Ahazang: проверка сертификата Let'"'"'s Encrypt\nhttp://%s {\n    root * /var/www/ahazang-acme\n    file_server\n}\n' "$DOMAIN" >> $CF
      caddy validate --config $CF --adapter caddyfile >/dev/null 2>&1 || { cp $CF.bak-ahazang $CF; echo "Caddyfile не прошёл проверку — вернул как было"; exit 1; }
      systemctl reload caddy
    fi
    certbot certonly --webroot -w /var/www/ahazang-acme -d $DOMAIN --agree-tos --register-unsafely-without-email -n
  else
    certbot certonly --standalone -d $DOMAIN --agree-tos --register-unsafely-without-email -n
  fi
fi
CERT=/etc/letsencrypt/live/$DOMAIN/fullchain.pem
KEY=/etc/letsencrypt/live/$DOMAIN/privkey.pem

echo "== Конфиг"
if [ ! -f $DIR/.env ]; then
  cat > $DIR/.env <<E
PORT=$PORT
DOMAIN=$DOMAIN
CERT=$CERT
KEY=$KEY
TURN_HOST=$DOMAIN
TURN_PORT=3478
TURNS_PORT=5349
TURN_SECRET=$(openssl rand -hex 24)
MAX_FILE_MB=100
FILE_DAYS=365
E
  [ -n "$PROXY_PROTOCOL" ] && echo "PROXY_PROTOCOL=1" >> $DIR/.env
  [ -f $DIR/.env.migrated ] && cat $DIR/.env.migrated >> $DIR/.env
fi
rm -f $DIR/.env.migrated
if [ -n "$ADMIN_IPS" ]; then sed -i '/^ADMIN_IPS=/d' $DIR/.env; echo "ADMIN_IPS=$ADMIN_IPS" >> $DIR/.env; fi
grep -q '^ADMIN_PASSWORD=' $DIR/.env || echo "ADMIN_PASSWORD=$(openssl rand -base64 15 | tr -d '/+=')" >> $DIR/.env
chmod 600 $DIR/.env; chmod 700 $DIR/data
SECRET=$(grep '^TURN_SECRET=' $DIR/.env | cut -d= -f2)

echo "== Сервер для звонков через посредника (coturn)"
cat > /etc/turnserver.conf <<E
listening-port=3478
tls-listening-port=5349
listening-ip=0.0.0.0
external-ip=$IP
realm=$DOMAIN
use-auth-secret
static-auth-secret=$SECRET
cert=$CERT
pkey=$KEY
min-port=40000
max-port=49999
fingerprint
no-cli
no-multicast-peers
no-tlsv1
no-tlsv1_1
stale-nonce=600
total-quota=200
denied-peer-ip=0.0.0.0-0.255.255.255
denied-peer-ip=10.0.0.0-10.255.255.255
denied-peer-ip=100.64.0.0-100.127.255.255
denied-peer-ip=127.0.0.0-127.255.255.255
denied-peer-ip=169.254.0.0-169.254.255.255
denied-peer-ip=172.16.0.0-172.31.255.255
denied-peer-ip=192.168.0.0-192.168.255.255
E
sed -i 's/^#\?TURNSERVER_ENABLED=.*/TURNSERVER_ENABLED=1/' /etc/default/coturn 2>/dev/null || true
# coturn должен читать ключ сертификата
chmod 755 /etc/letsencrypt/live /etc/letsencrypt/archive
chmod 644 /etc/letsencrypt/archive/$DOMAIN/privkey*.pem
systemctl enable coturn >/dev/null; systemctl restart coturn

echo "== Служба ahazang"
cat > /etc/systemd/system/ahazang.service <<E
[Unit]
Description=Ahazang
After=network-online.target
Wants=network-online.target
[Service]
WorkingDirectory=$DIR
ExecStart=$(command -v node) server.js
Restart=always
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
E
systemctl daemon-reload; systemctl enable ahazang >/dev/null; systemctl restart ahazang

# после продления сертификата — перезапуск (порт 80 при продлении свободен: certbot сам его занимает на минуту)
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nchmod 644 /etc/letsencrypt/archive/%s/privkey*.pem\nsystemctl restart ahazang coturn\n' "$DOMAIN" > /etc/letsencrypt/renewal-hooks/deploy/ahazang.sh
chmod +x /etc/letsencrypt/renewal-hooks/deploy/ahazang.sh

if [ -n "$VPN_BACKEND" ]; then
  sed -i "s/^PORT=.*/PORT=$PORT/" $DIR/.env
  grep -q '^PROXY_PROTOCOL=' $DIR/.env || echo "PROXY_PROTOCOL=1" >> $DIR/.env
  systemctl restart ahazang
  echo "== HAProxy на 443: $DOMAIN → Ahazang, остальное → $VPN_BACKEND"
  [ -f /etc/haproxy/haproxy.cfg ] && [ ! -f /etc/haproxy/haproxy.cfg.bak-ahazang ] && cp /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.bak-ahazang
  cat > /etc/haproxy/haproxy.cfg <<E
global
    log /dev/log local0
    maxconn 20000
defaults
    mode tcp
    log global
    timeout connect 5s
    timeout client 1h
    timeout server 1h
frontend tls443
    bind :443
    tcp-request inspect-delay 5s
    tcp-request content accept if { req_ssl_hello_type 1 }
    tcp-request content accept if { req.len ge 16 } !{ req_ssl_hello_type 1 }
    use_backend ahazang if { req.ssl_sni -i $DOMAIN }
    default_backend vpn
backend ahazang
    server ahazang 127.0.0.1:$PORT send-proxy
backend vpn
    server vpn $VPN_BACKEND
E
  haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null
  systemctl enable haproxy >/dev/null; systemctl restart haproxy
fi

echo "== Ежедневная копия базы (14 дней, /var/backups/ahazang)"
cat > /etc/cron.daily/ahazang-backup <<'E'
#!/bin/sh
mkdir -p /var/backups/ahazang && chmod 700 /var/backups/ahazang
tar czf /var/backups/ahazang/db-$(date +%F).tgz -C /opt/ahazang data/db.json .env 2>/dev/null
find /var/backups/ahazang -name 'db-*.tgz' -mtime +14 -delete
E
chmod +x /etc/cron.daily/ahazang-backup

echo "== Фаервол"
if command -v ufw >/dev/null && ufw status | grep -q active; then
  ufw allow 80/tcp; ufw allow 443/tcp; ufw allow 3478; ufw allow 5349/tcp; ufw allow 40000:49999/udp
else
  echo "ufw не включён — если у хостинга есть внешний фаервол, откройте: 80/tcp, $PORT/tcp, 3478 tcp+udp, 5349/tcp, 40000-49999/udp"
fi

sleep 2; systemctl --no-pager -l status ahazang | head -5
echo
PUB=$([ -n "$VPN_BACKEND" ] || [ "$PORT" = 443 ] || echo ":$PORT")
echo "Готово: https://$DOMAIN$PUB  (в браузере — страница «Скачайте приложение»)"
echo "Админка: https://$DOMAIN$PUB/admin.html"
echo "Пароль администратора: $(grep '^ADMIN_PASSWORD=' $DIR/.env | cut -d= -f2)   (хранится в $DIR/.env)"

#!/bin/bash
# Ahazang на сервере, где 443/tcp занят VPN (AnyTLS / sing-box): одной командой.
#   cd /root/Heraxos-main/server && bash share443.sh
# Что делает:
#   1) переводит VPN (/etc/anytls/config.json) с 443 на 127.0.0.1-доступный порт 4443 (копия — config.json.bak);
#   2) ставит Ahazang (install.sh с VPN_BACKEND) — HAProxy на 443 делит подключения по имени домена;
#   3) кладёт ключ Apple /root/apns.p8 на место;
#   4) проверяет, что всё слушает; при ошибке — возвращает VPN на 443 как было.
set -u
DOMAIN=${DOMAIN:-ahazang.klegal.ru}
VPNCONF=${VPNCONF:-/etc/anytls/config.json}
VPNSVC=${VPNSVC:-anytls}
IP=${IP:-$(curl -s --max-time 5 https://api.ipify.org)}
SRC=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "Запустите от root"; exit 1; }

rollback() {
  echo; echo "!! Ошибка: $1"; echo "== Возвращаю VPN на 443"
  systemctl stop haproxy 2>/dev/null; systemctl disable haproxy 2>/dev/null
  [ -f $VPNCONF.bak ] && cp $VPNCONF.bak $VPNCONF && systemctl restart $VPNSVC
  sleep 2; ss -lntp | grep -E ':443 ' || true
  echo "VPN восстановлен. Ahazang не установлен — пришлите этот вывод."
  exit 1
}

echo "== 1/4 VPN: 443 → 4443"
[ -f $VPNCONF ] || { echo "Не найден $VPNCONF"; exit 1; }
if grep -qE '"listen_port": *443\b' $VPNCONF; then
  [ -f $VPNCONF.bak ] || cp $VPNCONF $VPNCONF.bak
  sed -i 's/"listen_port": *443\b/"listen_port": 4443/' $VPNCONF
  sing-box check -c $VPNCONF || { cp $VPNCONF.bak $VPNCONF; echo "Настройки VPN не прошли проверку — вернул как было"; exit 1; }
  systemctl restart $VPNSVC; sleep 2
elif grep -qE '"listen_port": *4443\b' $VPNCONF; then echo "VPN уже на 4443"
else echo "В $VPNCONF нет listen_port 443 — ничего не трогаю"; grep -n 'listen' $VPNCONF; exit 1; fi
ss -lntp | grep -qE '[:.]4443\s' || rollback "VPN не запустился на 4443"
if ss -lntp | grep -E '[:.]443\s' | grep -qv haproxy; then rollback "порт 443 всё ещё занят"; fi
echo "VPN слушает 4443"

echo "== 2/4 Установка Ahazang (IP $IP)"
IP=$IP VPN_BACKEND=127.0.0.1:4443 DOMAIN=$DOMAIN bash "$SRC/install.sh" || rollback "установка Ahazang не прошла"

echo "== 3/4 Ключ Apple для звонков на iPhone"
if [ -f /root/apns.p8 ]; then
  KF=$(grep '^APNS_KEY_FILE=' /opt/ahazang/.env | cut -d= -f2); KF=${KF:-/opt/ahazang/apns.p8}
  mv /root/apns.p8 "$KF" && chmod 600 "$KF"
  grep -q '^APNS_KEY_FILE=' /opt/ahazang/.env || echo "APNS_KEY_FILE=$KF" >> /opt/ahazang/.env
  systemctl restart ahazang; echo "Ключ: $KF"
else echo "/root/apns.p8 нет — пропускаю (если ключ уже на месте, всё в порядке)"; fi

echo "== 4/4 Проверка"
sleep 3
ss -lntp | grep -E '[:.](443|4443|18443)\s'
systemctl is-active --quiet haproxy || rollback "HAProxy не запустился"
systemctl is-active --quiet ahazang || rollback "Ahazang не запустился"
CODE=$(curl -s -o /dev/null -w '%{http_code}' --resolve $DOMAIN:443:127.0.0.1 https://$DOMAIN/ || true)
echo "Ответ Ahazang через 443: $CODE"
journalctl -u ahazang -n 5 --no-pager
echo
echo "ГОТОВО: Ahazang — https://$DOMAIN (через HAProxy), VPN — тот же порт 443 для клиентов."
echo "Откат при необходимости: systemctl stop haproxy; cp $VPNCONF.bak $VPNCONF; systemctl restart $VPNSVC"

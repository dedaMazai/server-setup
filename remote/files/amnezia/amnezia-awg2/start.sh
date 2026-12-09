#!/bin/bash
echo "Container startup"

awg-quick down /opt/amnezia/awg/awg0.conf

if [ -f /opt/amnezia/awg/awg0.conf ]; then (awg-quick up /opt/amnezia/awg/awg0.conf); fi

# Клиенты VPN не ходят в частные сети: хост, контейнеры, Tailscale, друг к другу.
for net in 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16; do
  iptables -A FORWARD -i awg0 -d "$net" -j DROP
done
# Исходящий SMTP закрыт: спам через VPN не должен портить репутацию IP.
iptables -A FORWARD -i awg0 -p tcp --dport 25 -j DROP

iptables -A INPUT -i awg0 -j ACCEPT
iptables -A FORWARD -i awg0 -j ACCEPT
iptables -A OUTPUT -o awg0 -j ACCEPT

iptables -A FORWARD -i awg0 -o eth0 -s 10.8.1.0/24 -j ACCEPT
iptables -A FORWARD -m state --state ESTABLISHED,RELATED -j ACCEPT

iptables -t nat -A POSTROUTING -s 10.8.1.0/24 -o eth0 -j MASQUERADE

tail -f /dev/null

#!/usr/bin/env bash
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077

usage() {
    cat <<'EOF'
Gebruik op de bestaande Metasploitable 3 Ubuntu 14.04-VM:
  sudo bash metasploitable3-hard-mode.sh --interface eth1 --sequence 42101,42102,42103

Kies de naam van de host-only labinterface en drie verschillende TCP-poorten
vanaf 1024. De voorbeeldreeks dient ter illustratie. De statische HTTP-uitdaging
luistert op TCP 18989. Een juiste reeks geeft de bron-IP 30 seconden toegang.
De omgekeerde reeks sluit de toegang meteen.

Opties:
  --assets DIR         Lees de drie Rapid7-bestanden uit DIR in plaats van ze
                       via HTTPS op te halen. Gebruik de map files/flags uit
                       Rapid7-commit b3442cc893fe4fa5a63a8ec95267ab4ee9881c5c.
  --mysql-defaults PAD Gebruik een absoluut pad naar een root-eigen MySQL-
                       clientbestand (chmod 600 of 400). Standaard vraagt de
                       MySQL-client om het bestaande lokale rootwachtwoord.
  --help               Toon dit scherm.

Maak een VM-snapshot voor volledige rollback. Dit script installeert een
statische 5 of Diamonds-uitdaging en de drie passieve Rapid7-hardmodusflags.
EOF
}

fail() {
    printf 'Fout: %s\n' "$*" >&2
    exit 1
}

interface= sequence= assets= mysql_defaults=
while (( $# )); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --interface|--sequence|--assets|--mysql-defaults)
            (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || fail "Waarde ontbreekt bij $1."
            case "$1" in
                --interface) interface=$2 ;;
                --sequence) sequence=$2 ;;
                --assets) assets=$2 ;;
                --mysql-defaults) mysql_defaults=$2 ;;
            esac
            shift 2
            ;;
        *) fail "Onbekende optie $1. Zie --help." ;;
    esac
done

[[ "$interface" =~ ^[[:alnum:]][[:alnum:]_.-]{0,14}$ && "$interface" != lo ]] || fail 'Geef een labinterface op met --interface.'
[[ "$sequence" =~ ^[1-9][0-9]{3,4},[1-9][0-9]{3,4},[1-9][0-9]{3,4}$ ]] || fail 'Geef drie TCP-poorten op met --sequence.'
IFS=, read -r first second third <<< "$sequence"
for port in "$first" "$second" "$third"; do
    (( port >= 1024 && port <= 65535 && port != 18989 )) || fail 'Kies knockpoorten van 1024 t/m 65535, behalve 18989.'
done
[[ "$first" != "$second" && "$first" != "$third" && "$second" != "$third" ]] || fail 'Kies drie verschillende knockpoorten.'

(( EUID == 0 )) || fail 'Voer het script uit met sudo op de VM.'
grep -qx 'DISTRIB_RELEASE=14.04' /etc/lsb-release 2>/dev/null &&
    grep -qx 'DISTRIB_ID=Ubuntu' /etc/lsb-release || fail 'Ubuntu 14.04 is vereist.'
initctl version | grep -qi upstart || fail 'Een draaiende Upstart-init is vereist.'
command -v mysql >/dev/null || fail 'De bestaande MySQL-client ontbreekt.'
[[ "$(getent passwd leia_organa | cut -d: -f6)" == /home/leia_organa &&
    -d /home/leia_organa && ! -L /home/leia_organa ]] || fail 'Het Metasploitable-account leia_organa ontbreekt of heeft een afwijkende thuismap.'
address=$(ip -4 -o addr show dev "$interface" scope global | awk 'NR == 1 { split($4, a, "/"); print a[1] }')
[[ -n "$address" ]] || fail "Labinterface $interface heeft geen bruikbaar IPv4-adres."

mysql_args=(--no-defaults --user=root --password)
if [[ -n "$mysql_defaults" ]]; then
    [[ "$mysql_defaults" == /* && -f "$mysql_defaults" && ! -L "$mysql_defaults" ]] || fail 'Geef een absoluut pad naar een regulier MySQL-clientbestand.'
    case "$(stat -c '%u:%a' -- "$mysql_defaults")" in
        0:400|0:600) ;;
        *) fail 'Het MySQL-clientbestand moet van root zijn met modus 400 of 600.' ;;
    esac
    mysql_args=("--defaults-file=$mysql_defaults")
elif [[ -S /var/run/mysql-default/mysqld.sock ]]; then
    # Rapid7 provisions the Chef instance named "default" on this socket.
    mysql_args+=(--socket=/var/run/mysql-default/mysqld.sock)
fi

exec 9>/run/lock/ms3-hard-mode.lock
flock -n 9 || fail 'Er loopt al een migratie.'
work=$(mktemp -d /tmp/ms3-hard-mode.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'printf "Migratie onderbroken op regel %s. Controleer de foutmelding en voer het script opnieuw uit.\n" "$LINENO" >&2' ERR

revision=b3442cc893fe4fa5a63a8ec95267ab4ee9881c5c
base="https://raw.githubusercontent.com/rapid7/metasploitable3/$revision/chef/cookbooks/metasploitable/files/flags"
packages=(knockd ipset iptables python3)
[[ -n "$assets" ]] || packages+=(curl ca-certificates)
missing=()
for package in "${packages[@]}"; do
    if [[ "$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null)" != 'install ok installed' ]]; then
        missing+=("$package")
    fi
done
if (( ${#missing[@]} )); then
    export DEBIAN_FRONTEND=noninteractive
    if ! apt-get -y --no-install-recommends install "${missing[@]}"; then
        # Use the signed Trusty archive if the VM's existing package lists are stale.
        cat > "$work/trusty.list" <<'EOF'
deb http://archive.ubuntu.com/ubuntu/ trusty main universe
deb http://archive.ubuntu.com/ubuntu/ trusty-updates main universe
deb http://security.ubuntu.com/ubuntu/ trusty-security main universe
EOF
        apt_options=(-o "Dir::Etc::sourcelist=$work/trusty.list" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0)
        apt-get "${apt_options[@]}" update
        apt-get "${apt_options[@]}" -y --no-install-recommends install "${missing[@]}"
    fi
fi

while read -r hash file; do
    if [[ -n "$assets" ]]; then
        cp -- "$assets/$file" "$work/$file"
    else
        curl --fail --silent --show-error --proto '=https' --connect-timeout 10 \
            --max-time 120 --retry 2 -o "$work/$file" "$base/$file"
    fi
    printf '%s  %s\n' "$hash" "$work/$file" | sha256sum --check --status || fail "SHA-256 komt niet overeen voor $file."
done <<'EOF'
b8ee10c812cc659cf01269f92807c9067df71aba1be651f8616a2b30fb8225ba  2_of_spades.pcapng
0738fb815bec20b880b3dc8d02cb43df106153afb2ce8600da19364faf116d51  joker.png
97e9a7d7890da69bb3bdbe1e6a4ce0465ead93054288326a6cffe83c3a5f0651  super_secret_db.sql
EOF

pcap=/home/leia_organa/2_of_spades.pcapng
joker=/etc/joker.png
for target in "$pcap" "$joker"; do
    [[ ! -L "$target" ]] || fail "Symbolische link op $target."
    if [[ -e "$target" ]]; then
        [[ -f "$target" ]] && cmp -s -- "$work/${target##*/}" "$target" || fail "Er bestaat al andere inhoud op $target."
    fi
done

config_dir=/etc/ms3-hard-mode
knock_job=ms3-hard-mode-knockd
http_job=ms3-hard-mode-http
knockd_path=$(command -v knockd)
ipset_path=$(command -v ipset)
iptables_path=$(command -v iptables)
ip_path=$(command -v ip)
knock_status=$(initctl status "$knock_job" 2>/dev/null || true)
http_status=$(initctl status "$http_job" 2>/dev/null || true)
if [[ "$http_status" != *'start/running'* ]] &&
    ss -ltn | awk '$4 ~ /:18989$/ { found=1 } END { exit !found }'; then
    fail 'TCP-poort 18989 is al in gebruik.'
fi

cat > "$work/knockd.conf" <<EOF
[options]
    UseSyslog

[openFlag]
    sequence = $sequence
    seq_timeout = 15
    tcpflags = syn,!ack
    command = $ipset_path -exist add ms3_hard_mode_v4 %IP% timeout 30

[closeFlag]
    sequence = $third,$second,$first
    seq_timeout = 15
    tcpflags = syn,!ack
    command = $ipset_path -exist del ms3_hard_mode_v4 %IP%
EOF

cat > "$work/firewall.sh" <<EOF
#!/bin/bash
set -euo pipefail
ipset=$ipset_path
iptables=$iptables_path
interface=$interface
EOF
cat >> "$work/firewall.sh" <<'EOF'
exec 8>/run/lock/ms3-hard-firewall.lock
flock -w 10 8
"$ipset" -exist create ms3_hard_mode_v4 hash:ip family inet timeout 30
if [[ ${1:-} == reset ]]; then
    "$ipset" flush ms3_hard_mode_v4
fi

# Keep the port closed while replacing the live chain, including on failure.
guard=(-p tcp --dport 18989 -m comment --comment ms3-hard-mode-refresh -j DROP)
jump=(-p tcp --dport 18989 -j MS3_HARD_MODE)
"$iptables" -w -I INPUT 1 "${guard[@]}"
if ! "$iptables" -w -S MS3_HARD_MODE >/dev/null 2>&1; then
    "$iptables" -w -N MS3_HARD_MODE
fi
"$iptables" -w -F MS3_HARD_MODE
"$iptables" -w -A MS3_HARD_MODE -i "$interface" -m set --match-set ms3_hard_mode_v4 src -j ACCEPT
"$iptables" -w -A MS3_HARD_MODE -j DROP
while "$iptables" -w -C INPUT "${jump[@]}" 2>/dev/null; do
    "$iptables" -w -D INPUT "${jump[@]}"
done
"$iptables" -w -I INPUT 1 "${jump[@]}"
while "$iptables" -w -C INPUT "${guard[@]}" 2>/dev/null; do
    "$iptables" -w -D INPUT "${guard[@]}"
done
EOF

cat > "$work/if-up" <<EOF
#!/bin/sh
# Reapply after the base image's if-pre-up iptables restore.
exec /bin/bash $config_dir/firewall.sh
EOF

cat > "$work/flag_http.py" <<'EOF'
from http.server import BaseHTTPRequestHandler, HTTPServer
import sys


class FlagHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != '/':
            self.send_error(404)
            return
        body = b'FLAG{5_of_diamonds_port_knocking}\n'
        self.send_response(200)
        self.send_header('Content-Type', 'text/plain; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class FlagServer(HTTPServer):
    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(3)
        return connection, address


FlagServer((sys.argv[1], 18989), FlagHandler).serve_forever()
EOF

cat > "$work/$knock_job.conf" <<EOF
description "Metasploitable 3 lab port knocking"
start on (local-filesystems and net-device-up IFACE=$interface)
stop on (runlevel [016] or net-device-down IFACE=$interface)
respawn
respawn limit 5 30
pre-start exec /bin/bash $config_dir/firewall.sh reset
exec $knockd_path -i $interface -c $config_dir/knockd.conf
EOF

cat > "$work/$http_job.conf" <<EOF
description "Metasploitable 3 static flag over HTTP"
start on started $knock_job
stop on (stopping $knock_job or runlevel [016])
setuid nobody
setgid nogroup
respawn
respawn limit 5 30
script
    address=\$($ip_path -4 -o addr show dev $interface scope global | /usr/bin/awk 'NR == 1 { split(\$4, a, "/"); print a[1] }')
    test -n "\$address"
    exec /usr/bin/python3 -I $config_dir/flag_http.py "\$address"
end script
EOF

if command -v init-checkconf >/dev/null && command -v dbus-launch >/dev/null; then
    init-checkconf "$work/$knock_job.conf"
    init-checkconf "$work/$http_job.conf"
fi

# Import in one local session, with temporary staging and an exact value check.
printf 'Importeer 8 of Hearts in de bestaande lokale MySQL-server.\n'
{
    cat <<'SQL'
CREATE DATABASE IF NOT EXISTS `super_secret_db`;
USE `super_secret_db`;
CREATE TABLE IF NOT EXISTS `flags` (
    `name` TEXT NOT NULL,
    `value` LONGBLOB NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=latin1;
SQL
    sed -e 's/^CREATE TABLE IF NOT EXISTS `flags`/CREATE TEMPORARY TABLE `ms3_hard_incoming`/' \
        -e 's/^INSERT INTO `flags`/INSERT INTO `ms3_hard_incoming`/' "$work/super_secret_db.sql"
    cat <<'SQL'
START TRANSACTION;
INSERT INTO `flags` (`name`, `value`)
    SELECT incoming.`name`, incoming.`value` FROM `ms3_hard_incoming` AS incoming
    LEFT JOIN `flags` AS current_flags ON BINARY current_flags.`name` = BINARY incoming.`name`
    WHERE current_flags.`name` IS NULL;
COMMIT;
SELECT IF(EXISTS(
    SELECT 1 FROM `flags` AS current_flags JOIN `ms3_hard_incoming` AS incoming
    ON BINARY current_flags.`name` = BINARY incoming.`name` AND current_flags.`value` = incoming.`value`
    WHERE incoming.`name` = '8_of_hearts'
), 'ok', 'conflict');
SQL
} > "$work/import.sql"
mysql_result=$(mysql "${mysql_args[@]}" --protocol=socket --batch --skip-column-names < "$work/import.sql")
[[ "$mysql_result" == ok ]] || fail 'De database bevat niet de verwachte flaginhoud. Bestaande waarden zijn behouden.'

install -T -m 0600 -o leia_organa -g "$(id -gn leia_organa)" "$work/2_of_spades.pcapng" "$pcap"
install -T -m 0600 -o root -g root "$work/joker.png" "$joker"

# Stop the listener before replacing its configuration or reapplying firewall rules.
if [[ "$http_status" == *'start/'* ]]; then initctl stop "$http_job"; fi
if [[ "$knock_status" == *'start/'* ]]; then initctl stop "$knock_job"; fi
install -d -m 0755 -o root -g root "$config_dir"
install -T -m 0600 "$work/knockd.conf" "$config_dir/knockd.conf"
install -T -m 0700 "$work/firewall.sh" "$config_dir/firewall.sh"
install -T -m 0644 "$work/flag_http.py" "$config_dir/flag_http.py"
install -T -m 0755 "$work/if-up" /etc/network/if-up.d/zz-ms3-hard-mode
install -T -m 0644 "$work/$knock_job.conf" "/etc/init/$knock_job.conf"
install -T -m 0644 "$work/$http_job.conf" "/etc/init/$http_job.conf"
initctl reload-configuration
initctl start "$knock_job"

# Upstart starts HTTP from the knockd job event. Wait for the socket to bind.
for (( attempt=0; attempt<20; attempt++ )); do
    if ss -ltn | awk -v endpoint="$address:18989" '$4 == endpoint { found=1 } END { exit !found }'; then
        break
    fi
    sleep 0.25
done
(( attempt < 20 )) || fail "De HTTP-dienst luistert niet. Zie /var/log/upstart/$http_job.log."
initctl status "$knock_job" | grep 'start/running'
initctl status "$http_job" | grep 'start/running'
"$iptables_path" -w -C INPUT -p tcp --dport 18989 -j MS3_HARD_MODE
printf 'Migratie klaar. Labendpoint: http://%s:18989/\n' "$address"
printf 'Controleer vanaf de labclient dat de poort dicht is, opent na de juiste reeks en 30 seconden later weer dicht is.\n'

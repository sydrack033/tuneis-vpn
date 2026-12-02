#!/bin/sh
# Palo Alto GlobalProtect com usuario e senha, pelo openconnect (--protocol=gp).
#
# O openconnect faz o login no PORTAL (VPN_GATEWAY), pega a lista de gateways e entra no
# primeiro (ou no de VPN_GRUPO, o "--authgroup"). A senha vem de /run/segredos/senha e chega
# ao openconnect pela entrada padrao (--passwd-on-stdin), como no openfortivpn: nunca na
# linha de comando. --passwd-on-stdin para de tentar quando a senha e recusada (nao reenvia).
# VPN_OTP (opcional): o codigo do segundo fator, mandado SO se o gateway fizer o desafio
# (<challenge>) depois da senha: vai como a segunda linha da entrada padrao. Push no celular
# nao precisa de codigo (o gateway espera a aprovacao).
#
# Ambiente: VPN_GATEWAY, VPN_PORT (padrao 443), VPN_USER, VPN_TRUSTED_CERT (opcional,
# pin-sha256:<base64> de quem nao usa CA publica), VPN_GRUPO (opcional), VPN_OTP (opcional),
# FORWARDS (repasses). Marcas do log: TUNEL_OK ip=<ip>, TUNEL_FALHOU: <motivo>, TUNEL_CAIU.
# O que o openconnect faz e o que ele nao faz (HIP, segundo fator) esta na documentacao dele:
# https://www.infradead.org/openconnect/globalprotect.html
set -eu

log() { echo "[tunel] $*"; }

: "${VPN_GATEWAY:?defina VPN_GATEWAY}"
: "${VPN_USER:?defina VPN_USER}"
VPN_PORT="${VPN_PORT:-443}"
SENHA_ARQ=/run/segredos/senha
LOG=/run/vpn.log
PRONTO=/run/cisco-pronto
DNS_ARQ=/run/cisco-dns/resolv.conf

if [ ! -s "$SENHA_ARQ" ]; then
  log "ERRO: arquivo de senha ausente ou vazio"
  exit 2
fi

IP_ETH0=$(ip -o -4 addr show eth0 | awk '{split($4, a, "/"); print a[1]; exit}')
GW_DOCKER=$(ip -4 route show default dev eth0 | awk '{print $3; exit}')
DNS_DOCKER=$(sed -n 's/^nameserver[[:space:]]*\([^[:space:]#]*\).*/\1/p' /etc/resolv.conf)
if [ -z "$IP_ETH0" ]; then
  log "ERRO: o container esta sem endereco na eth0"
  exit 2
fi

umask 077
mkdir -p /run/cisco-dns
rm -f "$PRONTO" "$DNS_ARQ"
: > "$LOG"

# a senha so na memoria deste shell; o Hub apaga o arquivo quando ve "segredos lidos"
SENHA=$(cat "$SENHA_ARQ")
log "segredos lidos"

set --
for c in ${VPN_TRUSTED_CERT:-}; do set -- "$@" --servercert "$c"; done
# O gateway vai SEMPRE escolhido: VPN_GRUPO ou, sem ele, o proprio portal (costuma estar na lista).
# Sem --authgroup, com o codigo na entrada padrao o openconnect PERGUNTA o gateway quando o portal
# oferece mais de um -- e o codigo vira a resposta ("Auth choice ... not available"; medido num
# portal com 4 gateways em 30.11.2026). Nome que nao esta na lista: o log mostra a lista.
set -- "$@" --authgroup "${VPN_GRUPO:-$VPN_GATEWAY}"

log "conectando em $VPN_GATEWAY:$VPN_PORT como $VPN_USER"
# sem codigo: --non-inter (nenhuma pergunta a mais); com codigo: a 2a linha responde o desafio
if [ -n "${VPN_OTP:-}" ]; then
  printf '%s\n%s\n' "$SENHA" "$VPN_OTP" | openconnect --protocol=gp --user="$VPN_USER" --passwd-on-stdin \
    --os=win --interface tun0 --script /cisco-rota.sh "$@" "https://$VPN_GATEWAY:$VPN_PORT/" >> "$LOG" 2>&1 &
else
  printf '%s\n' "$SENHA" | openconnect --protocol=gp --user="$VPN_USER" --passwd-on-stdin --non-inter \
    --os=win --interface tun0 --script /cisco-rota.sh "$@" "https://$VPN_GATEWAY:$VPN_PORT/" >> "$LOG" 2>&1 &
fi
VPN_PID=$!
SENHA=
tail -n +1 -f --pid="$VPN_PID" "$LOG" &
LOG_PID=$!
fim_do_log() { wait "$LOG_PID" 2>/dev/null || true; }

encerrar() {
  log "encerrando o tunel"
  kill -TERM "$VPN_PID" 2>/dev/null || true
  wait "$VPN_PID" 2>/dev/null || true
  fim_do_log
  exit 0
}
trap encerrar TERM INT

falhou() {
  kill -TERM "$VPN_PID" 2>/dev/null || true
  wait "$VPN_PID" 2>/dev/null || true
  fim_do_log
  log "TUNEL_FALHOU: $*"
  exit 1
}

# 3 min: da tempo de aprovar um push no celular
i=0
until [ -s "$PRONTO" ]; do
  kill -0 "$VPN_PID" 2>/dev/null || falhou "o openconnect terminou antes de subir o tunel"
  i=$((i + 1))
  [ "$i" -lt 180 ] || falhou "tempo esgotado esperando o tunel"
  sleep 1
done
IP_VPN=$(cat "$PRONTO")
kill -0 "$VPN_PID" 2>/dev/null || falhou "o tunel caiu logo depois de subir"

if [ -n "$GW_DOCKER" ]; then
  ip route replace "$GW_DOCKER/32" dev eth0 || log "aviso: nao consegui fixar a rota para $GW_DOCKER"
fi

. /proxies.sh
dns_so_da_vpn "$DNS_DOCKER" "$DNS_ARQ"
subir_proxies "$IP_ETH0"

log "TUNEL_OK ip=$IP_VPN"

wait "$VPN_PID" || true
fim_do_log
log "TUNEL_CAIU"
exit 1

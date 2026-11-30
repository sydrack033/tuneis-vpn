#!/bin/sh
# Cisco AnyConnect / Secure Client (ASA ou FTD) com login SSO (SAML), pelo openconnect.
#
# O login no navegador acontece FORA do container: o SAP MCP Hub faz o que o cliente da Cisco
# faz (config-auth "init" -> pagina SAML -> cookie acSamlv2Token -> config-auth "auth-reply") e
# recebe do gateway o cookie da sessao da VPN. Aqui chegam, em /run/segredos/senha:
#   COOKIE=<base64>     o cookie da sessao (webvpn): vale uma vez, por pouco tempo
#   CERT=pin-sha256:<base64>  a chave publica do certificado que o gateway mostrou no login (o
#                       openconnect so aceita esse; o "sha256:" do certificado inteiro ele recusa)
# O arquivo e lido uma vez e o Hub o apaga quando aparece "segredos lidos" no log.
# O caminho do login e o mesmo dos projetos abertos openconnect-sso / openconnect-saml.
#
# Ambiente: VPN_GATEWAY, VPN_PORT (padrao 443) e FORWARDS (repasses, como na VPN SSL).
# Marcas do log, as mesmas dos outros tipos: TUNEL_OK ip=<ip>, TUNEL_FALHOU: <motivo>, TUNEL_CAIU.
set -eu

log() { echo "[tunel] $*"; }

: "${VPN_GATEWAY:?defina VPN_GATEWAY}"
VPN_PORT="${VPN_PORT:-443}"
SENHA_ARQ=/run/segredos/senha
LOG=/run/vpn.log
PRONTO=/run/cisco-pronto
DNS_ARQ=/run/cisco-dns/resolv.conf
# a versao que o Hub anuncia no login: o gateway amarra a sessao ao cliente que a pediu
VERSAO_CLIENTE="${CISCO_VERSAO:-4.10.07073}"

if [ ! -s "$SENHA_ARQ" ]; then
  log "ERRO: arquivo de senha ausente ou vazio"
  log "TUNEL_FALHOU: sem credencial"
  exit 2
fi
campo() { sed -n "s/^$1=//p" "$SENHA_ARQ" | head -n 1 | tr -d '\r'; }
COOKIE_B64=$(campo COOKIE)
CERT=$(campo CERT)
if [ -z "$COOKIE_B64" ] || [ -z "$CERT" ]; then
  log "ERRO: arquivo de senha ausente ou vazio (falta COOKIE ou CERT)"
  log "TUNEL_FALHOU: credencial incompleta"
  exit 2
fi
case "$COOKIE_B64" in *[!A-Za-z0-9+/=]*) log "TUNEL_FALHOU: credencial invalida"; exit 2 ;; esac
case "$CERT" in pin-sha256:*) ;; *) log "TUNEL_FALHOU: certificado invalido"; exit 2 ;; esac
case "${CERT#pin-sha256:}" in *[!A-Za-z0-9+/=]*|'') log "TUNEL_FALHOU: certificado invalido"; exit 2 ;; esac

IP_ETH0=$(ip -o -4 addr show eth0 | awk '{split($4, a, "/"); print a[1]; exit}')
GW_DOCKER=$(ip -4 route show default dev eth0 | awk '{print $3; exit}')
# o DNS do Docker, antes de a VPN subir (ver dns_so_da_vpn)
DNS_DOCKER=$(sed -n 's/^nameserver[[:space:]]*\([^[:space:]#]*\).*/\1/p' /etc/resolv.conf)
if [ -z "$IP_ETH0" ]; then
  log "ERRO: o container esta sem endereco na eth0"
  exit 2
fi

umask 077
mkdir -p /run/cisco-dns
rm -f "$PRONTO" "$DNS_ARQ"
: > "$LOG"

# O cookie vai pela entrada padrao (nunca na linha de comando) e o arquivo sai de cena.
COOKIE=$(printf '%s' "$COOKIE_B64" | base64 -d)
log "segredos lidos"

log "conectando em $VPN_GATEWAY:$VPN_PORT"
printf '%s\n' "$COOKIE" | openconnect --protocol=anyconnect --cookie-on-stdin \
  --servercert "$CERT" --useragent "AnyConnect Windows $VERSAO_CLIENTE" --version-string "$VERSAO_CLIENTE" \
  --os=win --interface tun0 --script /cisco-rota.sh --non-inter \
  "https://$VPN_GATEWAY:$VPN_PORT/" >> "$LOG" 2>&1 &
VPN_PID=$!
COOKIE=
tail -n +1 -f --pid="$VPN_PID" "$LOG" &
LOG_PID=$!
fim_do_log() { wait "$LOG_PID" 2>/dev/null || true; }

encerrar() {
  log "encerrando o tunel"
  kill -TERM "$VPN_PID" 2>/dev/null || true   # openconnect manda o logout ao gateway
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

# O /cisco-rota.sh grava $PRONTO quando o vpnc-script terminou de configurar o tun0.
i=0
until [ -s "$PRONTO" ]; do
  kill -0 "$VPN_PID" 2>/dev/null || falhou "o openconnect terminou antes de subir o tunel"
  i=$((i + 1))
  [ "$i" -lt 120 ] || falhou "tempo esgotado esperando o tunel"
  sleep 1
done
IP_VPN=$(cat "$PRONTO")
kill -0 "$VPN_PID" 2>/dev/null || falhou "o tunel caiu logo depois de subir"

# Uma rota da VPN que cubra o gateway da bridge do Docker (ou a rota padrao, em VPN de tunel
# inteiro) desviaria para o tun0 as respostas das portas publicadas. Uma /32 pela eth0 ganha.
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

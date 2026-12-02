#!/bin/sh
# VPN SSL do FortiGate com login SSO (SAML) -- o perfil do FortiClient com "Enable Single Sign On
# (SSO) for VPN Tunnel", que abre a pagina da Microsoft (ou de outro provedor) no navegador.
#
# O login acontece FORA do container: o SAP MCP Hub abre https://<gateway>/remote/saml/start numa
# janela dele, a pessoa entra na conta do provedor e o gateway grava o cookie SVPNCOOKIE da
# sessao da VPN. E o mesmo caminho do projeto aberto openfortivpn-webview. Aqui chegam, em
# /run/segredos/senha:
#   COOKIE=<base64>   o SVPNCOOKIE (so o valor): vale uma sessao
#   CERT=<sha256>     o SHA-256 (hexa) do certificado que o gateway mostrou no login: o openfortivpn
#                     so aceita esse (ou um de CA publica, ou um do VPN_TRUSTED_CERT)
# O arquivo e lido uma vez e o Hub o apaga quando aparece "segredos lidos" no log.
#
# Ambiente: VPN_GATEWAY, VPN_PORT (padrao 443), VPN_TRUSTED_CERT e FORWARDS (como na VPN SSL).
# Marcas do log, as mesmas dos outros tipos: TUNEL_OK ip=<ip>, TUNEL_FALHOU: <motivo>, TUNEL_CAIU.
set -eu

log() { echo "[tunel] $*"; }

: "${VPN_GATEWAY:?defina VPN_GATEWAY}"
VPN_PORT="${VPN_PORT:-443}"
SENHA_ARQ=/run/segredos/senha
CFG=/run/openfortivpn.conf
LOG=/run/vpn.log

if [ ! -s "$SENHA_ARQ" ]; then
  log "ERRO: arquivo de senha ausente ou vazio"
  log "TUNEL_FALHOU: sem credencial"
  exit 2
fi
campo() { sed -n "s/^$1=//p" "$SENHA_ARQ" | head -n 1 | tr -d '\r'; }
COOKIE_B64=$(campo COOKIE)
CERT=$(campo CERT)
if [ -z "$COOKIE_B64" ]; then
  log "ERRO: arquivo de senha ausente ou vazio (falta COOKIE)"
  log "TUNEL_FALHOU: credencial incompleta"
  exit 2
fi
case "$COOKIE_B64" in *[!A-Za-z0-9+/=]*) log "TUNEL_FALHOU: credencial invalida"; exit 2 ;; esac
case "$CERT" in *[!0-9a-f]*) log "TUNEL_FALHOU: certificado invalido"; exit 2 ;; esac
if [ -n "$CERT" ] && [ "${#CERT}" -ne 64 ]; then log "TUNEL_FALHOU: certificado invalido"; exit 2; fi

# IP da eth0 (onde os proxies escutam) e gateway da bridge do Docker (de onde chegam as
# conexoes das portas publicadas). Lidos antes de a VPN mexer nas rotas.
IP_ETH0=$(ip -o -4 addr show eth0 | awk '{split($4, a, "/"); print a[1]; exit}')
GW_DOCKER=$(ip -4 route show default dev eth0 | awk '{print $3; exit}')
# o DNS do Docker, antes de a VPN por os dela (ver dns_so_da_vpn no proxies.sh)
DNS_DOCKER=$(sed -n 's/^nameserver[[:space:]]*\([^[:space:]#]*\).*/\1/p' /etc/resolv.conf)
if [ -z "$IP_ETH0" ]; then
  log "ERRO: o container esta sem endereco na eth0"
  exit 2
fi

umask 077
{
  echo "host = $VPN_GATEWAY"
  echo "port = $VPN_PORT"
  for c in $CERT ${VPN_TRUSTED_CERT:-}; do echo "trusted-cert = $c"; done
  echo "set-dns = 1"
  echo "pppd-use-peerdns = 1"
  echo "set-routes = 1"
} > "$CFG"

: > "$LOG"

# O cookie vai pela entrada padrao (nunca na linha de comando) e o arquivo sai de cena.
COOKIE=$(printf '%s' "$COOKIE_B64" | base64 -d)
log "segredos lidos"

log "conectando em $VPN_GATEWAY:$VPN_PORT com o login SSO"
printf '%s\n' "$COOKIE" | openfortivpn -c "$CFG" --cookie-on-stdin >> "$LOG" 2>&1 &
VPN_PID=$!
COOKIE=
COOKIE_B64=
tail -n +1 -f --pid="$VPN_PID" "$LOG" | sed -u -e '/^$/d' &
LOG_PID=$!

# Espera o repasse do log acabar: o marcador TUNEL_* tem que ser a ultima linha.
fim_do_log() { wait "$LOG_PID" 2>/dev/null || true; }

encerrar() {
  log "encerrando o tunel"
  kill -TERM "$VPN_PID" 2>/dev/null || true   # o openfortivpn manda o logout ao gateway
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

# Sem senha nem token a esperar: o cookie ja e a sessao. 2 minutos cobrem gateway lento.
i=0
until grep -q "Tunnel is up and running" "$LOG"; do
  kill -0 "$VPN_PID" 2>/dev/null || falhou "openfortivpn terminou antes de subir o tunel"
  i=$((i + 1))
  [ "$i" -lt 120 ] || falhou "tempo esgotado esperando o tunel"
  sleep 1
done

# O tunel pode cair no mesmo instante em que sobe: confere antes de anunciar.
IP_VPN=$(ip -o -4 addr show ppp0 2>/dev/null | awk '{print $4; exit}')
if ! kill -0 "$VPN_PID" 2>/dev/null || [ -z "$IP_VPN" ]; then
  falhou "o tunel caiu logo depois de subir"
fi

# Uma rota da VPN que cubra o gateway da bridge do Docker (ex.: 172.17.0.0/16) desviaria
# para o tunel as respostas das portas publicadas. Uma rota /32 pela eth0 sempre ganha.
if [ -n "$GW_DOCKER" ]; then
  ip route replace "$GW_DOCKER/32" dev eth0 || log "aviso: nao consegui fixar a rota para $GW_DOCKER"
fi

. /proxies.sh
dns_so_da_vpn "$DNS_DOCKER"
subir_proxies "$IP_ETH0"

log "TUNEL_OK ip=$IP_VPN"

# Fica vivo enquanto a VPN estiver de pe; se cair, o container para.
wait "$VPN_PID" || true
fim_do_log
log "TUNEL_CAIU"
exit 1

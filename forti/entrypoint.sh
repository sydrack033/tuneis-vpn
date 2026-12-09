#!/bin/sh
# Sobe a VPN SSL do FortiGate e, quando o túnel estiver de pé, abre:
#   - SOCKS5 na porta 1080 (navegador, Eclipse, Proxifier...)
#   - proxy HTTP na porta 8888 (ferramentas que só entendem HTTP_PROXY)
#   - um repasse TCP para cada item de FORWARDS ("porta_local=host:porta ...")
# Tudo isso escuta só no IP da eth0, por onde chegam as portas que o Docker publica no
# 127.0.0.1 do Windows. Do lado da VPN (ppp0) ninguém consegue usar este container como proxy.
# A senha vem de /run/segredos/senha (montado só para leitura) e chega ao openfortivpn pela
# entrada padrão: não é gravada em nenhum arquivo do container.
set -eu

log() { echo "[tunel] $*"; }

# IPsec com login SSO (strongSwan), VPN SSL com login SSO (cookie da sessão), Cisco AnyConnect (SSO
# ou usuário e senha) e GlobalProtect (openconnect) têm o seu próprio caminho. Sem TIPO (o SAP MCP Hub até a 1.0.33 e o
# tunel.ps1 antigo não mandam) é a VPN SSL de sempre.
case "${TIPO:-forti-ssl}" in
  forti-ipsec-sso) exec /ipsec-sso.sh ;;
  forti-ssl-sso) exec /forti-sso.sh ;;
  cisco-anyconnect) exec /cisco.sh ;;
  cisco-senha) exec /cisco-senha.sh ;;
  paloalto-gp) exec /gp.sh ;;
esac

: "${VPN_GATEWAY:?defina VPN_GATEWAY}"
: "${VPN_USER:?defina VPN_USER}"
VPN_PORT="${VPN_PORT:-443}"
SENHA_ARQ=/run/segredos/senha
CFG=/run/openfortivpn.conf
LOG=/run/vpn.log

if [ ! -s "$SENHA_ARQ" ]; then
  log "ERRO: arquivo de senha ausente ou vazio"
  exit 2
fi

# IP da eth0 (onde os proxies escutam) e gateway da bridge do Docker (de onde chegam as
# conexões das portas publicadas). Lidos antes de a VPN mexer nas rotas.
IP_ETH0=$(ip -o -4 addr show eth0 | awk '{split($4, a, "/"); print a[1]; exit}')
GW_DOCKER=$(ip -4 route show default dev eth0 | awk '{print $3; exit}')
# o DNS do Docker, antes de a VPN pôr os dela (ver dns_so_da_vpn no proxies.sh)
DNS_DOCKER=$(sed -n 's/^nameserver[[:space:]]*\([^[:space:]#]*\).*/\1/p' /etc/resolv.conf)
if [ -z "$IP_ETH0" ]; then
  log "ERRO: o container esta sem endereco na eth0"
  exit 2
fi

umask 077
{
  echo "host = $VPN_GATEWAY"
  echo "port = $VPN_PORT"
  echo "username = $VPN_USER"
  for c in ${VPN_TRUSTED_CERT:-}; do echo "trusted-cert = $c"; done
  echo "set-dns = 1"
  echo "pppd-use-peerdns = 1"
  echo "set-routes = 1"
} > "$CFG"

: > "$LOG"

log "conectando em $VPN_GATEWAY:$VPN_PORT como $VPN_USER"
# Senha pela entrada padrão: assim ela vai exata (o arquivo de configuração do openfortivpn
# cortaria espaços no começo e no fim) e não fica escrita no container.
openfortivpn -c "$CFG" ${VPN_OTP:+"--otp=$VPN_OTP"} < "$SENHA_ARQ" >> "$LOG" 2>&1 &
VPN_PID=$!
# Repassa o log do openfortivpn ao "docker logs", sem o eco do prompt de senha (a senha vem
# do arquivo; não há nada a digitar). Com --pid o tail lê o arquivo até o fim e sai sozinho
# quando o openfortivpn termina, sem perder as últimas linhas (o motivo de uma queda).
tail -n +1 -f --pid="$VPN_PID" "$LOG" | sed -u -e 's/^VPN account password: *//' -e '/^$/d' &
LOG_PID=$!

# Espera o repasse do log acabar: o marcador TUNEL_* tem que ser a última linha.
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

# Espera o túnel (até 3 min: dá tempo de aprovar o push do FortiToken no celular)
i=0
until grep -q "Tunnel is up and running" "$LOG"; do
  kill -0 "$VPN_PID" 2>/dev/null || falhou "openfortivpn terminou antes de subir o tunel"
  i=$((i + 1))
  [ "$i" -lt 180 ] || falhou "tempo esgotado esperando o tunel"
  sleep 1
done

# O túnel pode cair no mesmo instante em que sobe: confere antes de anunciar.
IP_VPN=$(ip -o -4 addr show ppp0 2>/dev/null | awk '{print $4; exit}')
if ! kill -0 "$VPN_PID" 2>/dev/null || [ -z "$IP_VPN" ]; then
  falhou "o tunel caiu logo depois de subir"
fi

# Uma rota da VPN que cubra o gateway da bridge do Docker (ex.: 172.17.0.0/16) desviaria
# para o túnel as respostas das portas publicadas. Uma rota /32 pela eth0 sempre ganha.
if [ -n "$GW_DOCKER" ]; then
  ip route replace "$GW_DOCKER/32" dev eth0 || log "aviso: nao consegui fixar a rota para $GW_DOCKER"
fi

. /proxies.sh
dns_so_da_vpn "$DNS_DOCKER"
subir_proxies "$IP_ETH0"

log "TUNEL_OK ip=$IP_VPN"

# Fica vivo enquanto a VPN estiver de pé; se cair, o container para.
wait "$VPN_PID" || true
fim_do_log
log "TUNEL_CAIU"
exit 1

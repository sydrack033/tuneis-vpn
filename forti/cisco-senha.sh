#!/bin/sh
# Cisco AnyConnect / Secure Client (ASA ou FTD) com usuario e senha, pelo openconnect.
#
# O login e do proprio openconnect (como o gp.sh no GlobalProtect). A senha vem de
# /run/segredos/senha e chega ao openconnect pela entrada padrao (--passwd-on-stdin): nunca na
# linha de comando. VPN_GRUPO e o "UserGroup" do perfil do Cisco Secure Client: vai no fim da
# URL (https://<gateway>/<grupo>), como o cliente da Cisco faz.
#
# Segundo fator (ex.: DUO):
#   - push no celular: o gateway segura a resposta da senha ate a aprovacao; nada a digitar.
#   - codigo (VPN_OTP): so e mandado se o gateway PEDIR depois da senha.
# A entrada do openconnect e um FIFO controlado por este script, e nao um pipe com as duas
# linhas como no gp.sh: com senha recusada o openconnect mostra "Login failed." e pede a senha
# de novo, e a segunda linha do pipe (o codigo) iria como senha -- uma tentativa errada a mais
# na conta da pessoa (medido contra um ocserv falso, 09.12.2026). Aqui, quando o openconnect
# para numa pergunta, o script olha o log: com "Login failed" ele derruba sem responder; sem
# isso, responde UMA vez com o codigo (ou derruba, se nao houver codigo).
#
# O openconnect roda com -v: o log ganha os cabecalhos das respostas do gateway, que dizem por que
# ele recusou o tunel depois de aceitar o login (CONNECT 401). Senha nao aparece e o cookie da
# sessao sai como <elided> (conferido no ocserv falso); o corpo das respostas (com o token) so
# sairia com --dump-http-traffic, que NAO e usado.
#
# Ambiente: VPN_GATEWAY, VPN_PORT (padrao 443), VPN_USER, VPN_GRUPO (opcional),
# VPN_TRUSTED_CERT (opcional, pin-sha256:<base64> de quem nao usa CA publica), VPN_OTP
# (opcional), FORWARDS (repasses). Marcas do log: TUNEL_OK ip=<ip>, TUNEL_FALHOU: <motivo>,
# TUNEL_CAIU.
set -eu

log() { echo "[tunel] $*"; }

: "${VPN_GATEWAY:?defina VPN_GATEWAY}"
: "${VPN_USER:?defina VPN_USER}"
VPN_PORT="${VPN_PORT:-443}"
SENHA_ARQ=/run/segredos/senha
LOG=/run/vpn.log
ENTRADA=/run/openconnect-entrada
PRONTO=/run/cisco-pronto
DNS_ARQ=/run/cisco-dns/resolv.conf
# openconnect novo, compilado na imagem (o 9.12 do pacote falha com gateway em TLS 1.3: ver o Dockerfile)
OPENCONNECT=/opt/openconnect/openconnect
# o mesmo cliente que o cisco.sh anuncia
VERSAO_CLIENTE="${CISCO_VERSAO:-4.10.07073}"
# o que o ASA (e o ocserv) dizem quando a senha ou o codigo nao passam
RECUSA='Login failed|Login denied|Authentication failed|Access denied|Invalid username or password'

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
rm -f "$PRONTO" "$DNS_ARQ" "$ENTRADA"
: > "$LOG"
mkfifo -m 600 "$ENTRADA"
# openconnect que morre antes de ler nao pode derrubar este script calado (SIGPIPE no FIFO)
trap '' PIPE

# a senha so na memoria deste shell; o Hub apaga o arquivo quando ve "segredos lidos"
SENHA=$(cat "$SENHA_ARQ")
log "segredos lidos"

set --
for c in ${VPN_TRUSTED_CERT:-}; do set -- "$@" --servercert "$c"; done
URL="https://$VPN_GATEWAY:$VPN_PORT/${VPN_GRUPO:-}"

log "conectando em $VPN_GATEWAY:$VPN_PORT${VPN_GRUPO:+ (grupo $VPN_GRUPO)} como $VPN_USER"
"$OPENCONNECT" -v --protocol=anyconnect --user="$VPN_USER" --passwd-on-stdin \
  --useragent "AnyConnect Windows $VERSAO_CLIENTE" --version-string "$VERSAO_CLIENTE" \
  --os=win --interface tun0 --script /cisco-rota.sh "$@" "$URL" < "$ENTRADA" >> "$LOG" 2>&1 &
VPN_PID=$!
# abrir a ponta de escrita libera o openconnect (o FIFO so abre com as duas pontas)
exec 3> "$ENTRADA"
printf '%s\n' "$SENHA" >&3 || true
SENHA=
tail -n +1 -f --pid="$VPN_PID" "$LOG" &
LOG_PID=$!
fim_do_log() { wait "$LOG_PID" 2>/dev/null || true; }

encerrar() {
  log "encerrando o tunel"
  kill -TERM "$VPN_PID" 2>/dev/null || true   # openconnect manda o logout ao gateway
  wait "$VPN_PID" 2>/dev/null || true
  exec 3>&-
  fim_do_log
  exit 0
}
trap encerrar TERM INT

falhou() {
  kill -TERM "$VPN_PID" 2>/dev/null || true
  wait "$VPN_PID" 2>/dev/null || true
  exec 3>&-
  fim_do_log
  log "TUNEL_FALHOU: $*"
  exit 1
}

# O openconnect so deixa uma linha sem o fim de linha quando esta parado numa pergunta
# ("Password:", "Response:"...) esperando a entrada. Duas olhadas seguidas, para nao pegar
# uma linha no meio da escrita.
parado_numa_pergunta() {
  [ -n "$(tail -c 1 "$LOG" 2>/dev/null)" ] || return 1
  sleep 0.3
  [ -n "$(tail -c 1 "$LOG" 2>/dev/null)" ]
}

CODIGO_ENVIADO=0
# 3 min: da tempo de aprovar um push no celular
i=0
until [ -s "$PRONTO" ]; do
  kill -0 "$VPN_PID" 2>/dev/null || falhou "o openconnect terminou antes de subir o tunel"
  if parado_numa_pergunta; then
    if grep -qiE "$RECUSA" "$LOG"; then
      falhou "usuario, senha ou codigo recusados pelo gateway (nada foi reenviado)"
    elif tail -n 1 "$LOG" | grep -q "'yes' to accept"; then
      falhou "o certificado do gateway nao confere com o VPN_TRUSTED_CERT"
    elif tail -n 1 "$LOG" | grep -qE '\[[^]]*\|[^]]*\]: *$'; then
      # "GROUP: [A|B]:" -- o gateway quer que se escolha o grupo: falta o VPN_GRUPO
      falhou "o gateway pediu para escolher o grupo (preencha o grupo do perfil no tunel)"
    elif [ "$CODIGO_ENVIADO" = 1 ]; then
      falhou "o gateway pediu mais uma resposta depois do codigo"
    elif [ -n "${VPN_OTP:-}" ]; then
      printf '%s\n' "$VPN_OTP" >&3 || true
      CODIGO_ENVIADO=1
      echo >> "$LOG"
      log "codigo do segundo fator enviado"
    else
      falhou "o gateway pediu o codigo do segundo fator e nenhum foi digitado"
    fi
  fi
  i=$((i + 1))
  [ "$i" -lt 180 ] || falhou "tempo esgotado esperando o tunel"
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
exec 3>&-
fim_do_log
log "TUNEL_CAIU"
exit 1

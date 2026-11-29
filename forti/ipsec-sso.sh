#!/bin/sh
# IPsec IKEv2 do FortiGate com login SSO (SAML), pelo strongSwan.
#
# O login no navegador acontece FORA do container (o SAP MCP Hub faz o mesmo pedido que o
# FortiClient: POST https://<gateway>:<porta SSO>/saml_login com um UID, o navegador entra no
# provedor de login e o gateway devolve um tokenid). Aqui chegam, em /run/segredos/senha:
#   PSK=<base64>     a chave pré-compartilhada da VPN (igual para todos os usuários)
#   UID=<32 hex>     o mesmo UID do pedido de login: vira a identidade EAP
#   TOKEN=<base64>   o tokenid do SSO: vira a senha EAP (vale uma vez, por pouco tempo)
# O arquivo é lido uma vez e o Hub o apaga quando aparece "segredos lidos" no log.
#
# Ambiente: VPN_GATEWAY, VPN_LOCALID (o "Local ID" do perfil do FortiClient, opcional),
# VPN_PORT (IKE, padrão 500) e FORWARDS (repasses, como na VPN SSL).
# Marcas do log, as mesmas da VPN SSL: TUNEL_OK ip=<ip>, TUNEL_FALHOU: <motivo>, TUNEL_CAIU.
set -eu

log() { echo "[tunel] $*"; }

: "${VPN_GATEWAY:?defina VPN_GATEWAY}"
VPN_PORT="${VPN_PORT:-500}"
SENHA_ARQ=/run/segredos/senha
CONF=/etc/swanctl/conf.d/tunel.conf
LOGC=/run/charon.log

if [ ! -s "$SENHA_ARQ" ]; then
  log "ERRO: arquivo de senha ausente ou vazio"
  log "TUNEL_FALHOU: sem credencial"
  exit 2
fi
campo() { sed -n "s/^$1=//p" "$SENHA_ARQ" | head -n 1 | tr -d '\r'; }
PSK_B64=$(campo PSK)
UIDV=$(campo UID)
TOKEN_B64=$(campo TOKEN)
if [ -z "$PSK_B64" ] || [ -z "$UIDV" ] || [ -z "$TOKEN_B64" ]; then
  log "ERRO: arquivo de senha ausente ou vazio (falta PSK, UID ou TOKEN)"
  log "TUNEL_FALHOU: credencial incompleta"
  exit 2
fi
case "$UIDV" in *[!0-9A-Fa-f]*) log "TUNEL_FALHOU: UID invalido"; exit 2 ;; esac
case "$PSK_B64$TOKEN_B64" in *[!A-Za-z0-9+/=]*) log "TUNEL_FALHOU: credencial invalida"; exit 2 ;; esac

IP_ETH0=$(ip -o -4 addr show eth0 | awk '{split($4, a, "/"); print a[1]; exit}')
# o DNS do Docker, antes de a VPN subir (ver dns_so_da_vpn)
DNS_DOCKER=$(sed -n 's/^nameserver[[:space:]]*\([^[:space:]#]*\).*/\1/p' /etc/resolv.conf)
if [ -z "$IP_ETH0" ]; then
  log "ERRO: o container esta sem endereco na eth0"
  exit 2
fi

ID_LOCAL=""
[ -n "${VPN_LOCALID:-}" ] && ID_LOCAL="id = ${VPN_LOCALID}"

umask 077
mkdir -p /etc/swanctl/conf.d /etc/strongswan.d
mkdir -p /run/charon-dns
chown ipsec:ipsec /run/charon-dns 2>/dev/null || true
cat > /etc/strongswan.d/zz-tunel.conf <<EOF
charon {
  filelog {
    tunel {
      path = $LOGC
      time_format = %H:%M:%S
      default = 1
      enc = 0
      net = 0
      knl = 0
      asn = 0
      lib = 0
    }
  }
  syslog {
    daemon {
      default = -1
    }
  }
  # o charon do Alpine roda como o usuario ipsec, que nao grava no /etc/resolv.conf (root):
  # ali da "adding DNS server failed". Ele grava numa pasta dele; o dns_so_da_vpn copia de la.
  plugins {
    resolve {
      file = /run/charon-dns/resolv.conf
    }
  }
}
EOF
# Os segredos vão em base64 (0s...): aspas ou barras na PSK não quebram o arquivo.
cat > "$CONF" <<EOF
connections {
  tunel {
    version = 2
    remote_addrs = ${VPN_GATEWAY}
    remote_port = ${VPN_PORT}
    vips = 0.0.0.0
    encap = yes
    fragmentation = yes
    mobike = no
    dpd_delay = 30s
    keyingtries = 1
    proposals = aes256-aes128-sha256-sha384-sha1-prfsha256-prfsha384-prfsha1-ecp256-ecp384-ecp521-modp2048-modp1536-modp1024, aes256gcm16-aes128gcm16-prfsha256-prfsha384-ecp256-ecp384-modp2048
    local {
      auth = eap
      ${ID_LOCAL}
      eap_id = ${UIDV}
    }
    remote {
      auth = psk
    }
    children {
      tunel {
        remote_ts = 0.0.0.0/0
        esp_proposals = aes256-aes128-sha256-sha1, aes256gcm16-aes128gcm16, aes256-aes128-sha256-sha1-ecp256-ecp384-modp2048, aes256gcm16-aes128gcm16-ecp256-ecp384-modp2048
        dpd_action = clear
      }
    }
  }
}
secrets {
  ike-tunel {
    secret = 0s${PSK_B64}
  }
  eap-tunel {
    id = ${UIDV}
    secret = 0s${TOKEN_B64}
  }
}
EOF
: > "$LOGC"

/usr/lib/strongswan/charon >/dev/null 2>&1 &
CHARON_PID=$!
# o log do charon vai pro "docker logs" (o motivo de uma recusa aparece ali)
tail -n +1 -f --pid="$CHARON_PID" "$LOGC" &
LOG_PID=$!
fim_do_log() { wait "$LOG_PID" 2>/dev/null || true; }

parar_charon() {
  swanctl --terminate --ike tunel --timeout 10 >/dev/null 2>&1 || true
  kill -TERM "$CHARON_PID" 2>/dev/null || true
  wait "$CHARON_PID" 2>/dev/null || true
  fim_do_log
}
encerrar() {
  log "encerrando o tunel"
  parar_charon
  exit 0
}
trap encerrar TERM INT
falhou() {
  parar_charon
  log "TUNEL_FALHOU: $*"
  exit 1
}

i=0
until [ -S /var/run/charon.vici ]; do
  i=$((i + 1))
  [ "$i" -lt 40 ] || falhou "o strongSwan nao iniciou"
  sleep 0.25
done
swanctl --load-all >/dev/null || falhou "configuracao recusada pelo strongSwan"
# os segredos ja estao na memoria do charon: o arquivo some do container e o Hub apaga o dele
rm -f "$CONF"
log "segredos lidos"

log "conectando em $VPN_GATEWAY${VPN_LOCALID:+ (id $VPN_LOCALID)}"
swanctl --initiate --child tunel --timeout 60 >/dev/null 2>&1 || falhou "o gateway nao fechou o tunel"

IP_VPN=$(swanctl --list-sas --raw 2>/dev/null | sed -n 's/.*local-vips=\[\([0-9.]*\).*/\1/p' | head -n 1)
[ -n "$IP_VPN" ] || falhou "o tunel caiu logo depois de subir"

. /proxies.sh
dns_so_da_vpn "$DNS_DOCKER" /run/charon-dns/resolv.conf
subir_proxies "$IP_ETH0"

log "TUNEL_OK ip=$IP_VPN"

# Fica vivo enquanto a associação existir; se o gateway derrubar (DPD, logout), o container para.
while kill -0 "$CHARON_PID" 2>/dev/null && swanctl --list-sas --ike tunel 2>/dev/null | grep -q ESTABLISHED; do
  sleep 5 &
  wait $! || true
done
parar_charon
log "TUNEL_CAIU"
exit 1

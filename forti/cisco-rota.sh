#!/bin/sh
# Script de rede do openconnect (--script) no cisco.sh e no gp.sh. Chama o vpnc-script de sempre para o
# tun0 e as rotas, mas tira o DNS dele: o vpnc-script troca o /etc/resolv.conf por outro arquivo
# (mv), o que nao funciona no resolv.conf que o Docker monta. Os DNS e o dominio da VPN vao para
# /run/cisco-dns/resolv.conf e o dns_so_da_vpn (proxies.sh) copia de la, como no IPsec.
# No fim do "connect" grava /run/cisco-pronto com o IP da VPN: e o sinal de tunel de pe.
DNS_ARQ=/run/cisco-dns/resolv.conf

if [ "${reason:-}" = connect ]; then
  # "if", nao "[ ] && echo": sem dominio o && devolvia falso, o bloco tambem, e o mv nao
  # acontecia -- a VPN ficava sem DNS (GlobalProtect sem dominio de busca, 30.11.2026)
  {
    for ns in ${INTERNAL_IP4_DNS:-}; do echo "nameserver $ns"; done
    if [ -n "${CISCO_DEF_DOMAIN:-}" ]; then echo "search $CISCO_DEF_DOMAIN"; fi
  } > "$DNS_ARQ.tmp"
  mv "$DNS_ARQ.tmp" "$DNS_ARQ"
fi
INTERNAL_IP4_DNS=
INTERNAL_IP6_DNS=
CISCO_DEF_DOMAIN=
export INTERNAL_IP4_DNS INTERNAL_IP6_DNS CISCO_DEF_DOMAIN

for s in /etc/vpnc/vpnc-script /usr/share/vpnc-scripts/vpnc-script /usr/libexec/vpnc-scripts/vpnc-script; do
  if [ -x "$s" ]; then
    "$s"
    rc=$?
    if [ "${reason:-}" = connect ] && [ "$rc" -eq 0 ]; then
      echo "${INTERNAL_IP4_ADDRESS:-?}" > /run/cisco-pronto
    fi
    exit "$rc"
  fi
done
echo "[tunel] ERRO: vpnc-script nao encontrado" >&2
exit 1

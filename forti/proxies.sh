# Proxies do túnel (usado pelo entrypoint.sh e pelo ipsec-sso.sh com ". /proxies.sh").
# Tudo escuta só no IP da eth0, por onde chegam as portas que o Docker publica no 127.0.0.1
# do Windows. Do lado da VPN ninguém consegue usar este container como proxy.
#   subir_proxies <ip da eth0>
#     SOCKS5 na 1080, HTTP na 8888 e um repasse TCP por item de FORWARDS ("local=host:porta ...")
#   dns_so_da_vpn "<nameservers do Docker, lidos antes de a VPN subir>" [arquivo com os DNS da VPN]
#     O pppd poe os DNS da VPN no topo do /etc/resolv.conf e o do Docker continua embaixo (o
#     strongSwan, que roda como o usuario ipsec, e o openconnect do Cisco gravam no arquivo do
#     2o argumento, que tambem pode trazer o search). O
#     resolvedor do Alpine (musl) pergunta a TODOS ao mesmo tempo e fica com a primeira resposta:
#     o do Docker, fora da VPN, responde "nao existe" antes e os nomes internos do cliente falham.
#     Com DNS da VPN, ficam so eles (e o search). Sem DNS da VPN, nada muda.
dns_so_da_vpn() {
  novos=""
  extra=""
  [ -n "${2:-}" ] && [ -f "$2" ] && extra="$2"
  for ns in $(sed -n 's/^nameserver[[:space:]]*\([^[:space:]#]*\).*/\1/p' ${extra:+"$extra"} /etc/resolv.conf); do
    case " $(echo $1) $novos " in *" $ns "*) ;; *) novos="$novos $ns" ;; esac
  done
  [ -n "$novos" ] || return 0
  busca=$(grep -hE '^(search|domain)[[:space:]]' ${extra:+"$extra"} /etc/resolv.conf | head -n 1)
  { for ns in $novos; do echo "nameserver $ns"; done; [ -n "$busca" ] && echo "$busca"; } > /run/resolv.vpn
  # o resolv.conf e montado pelo Docker: escreve por cima (trocar o arquivo nao funciona)
  cat /run/resolv.vpn > /etc/resolv.conf
  log "DNS da VPN: $(echo $novos | wc -w) servidor(es)"
}

subir_proxies() {
  microsocks -i "$1" -p 1080 >/dev/null 2>&1 &

  printf 'Port 8888\nListen %s\nTimeout 600\nMaxClients 100\nDisableViaHeader Yes\nLogLevel Warning\n' \
    "$1" > /run/tinyproxy.conf
  tinyproxy -d -c /run/tinyproxy.conf >/dev/null 2>&1 &

  for f in ${FORWARDS:-}; do
    lport=${f%%=*}
    dest=${f#*=}
    socat TCP-LISTEN:"$lport",bind="$1",fork,reuseaddr TCP:"$dest",connect-timeout=10 >/dev/null 2>&1 &
    log "repasse :$lport -> $dest"
  done
}

# Proxies do túnel (usado pelo entrypoint.sh e pelo ipsec-sso.sh com ". /proxies.sh").
# Tudo escuta só no IP da eth0, por onde chegam as portas que o Docker publica no 127.0.0.1
# do Windows. Do lado da VPN ninguém consegue usar este container como proxy.
#   subir_proxies <ip da eth0>
#     SOCKS5 na 1080, HTTP na 8888 e um repasse TCP por item de FORWARDS ("local=host:porta ...")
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

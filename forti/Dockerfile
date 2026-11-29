# Túnel FortiGate (VPN SSL) isolado num container.
# openfortivpn faz a VPN; microsocks (SOCKS5) e tinyproxy (HTTP) expõem a rede do cliente;
# socat repassa portas fixas (SAP GUI 32NN, RFC 33NN) para quem não fala proxy.
# kmod (modprobe) é usado só pelo container auxiliar que carrega o ppp_async no kernel
# do Docker Desktop; o container do túnel em si roda só com NET_ADMIN + /dev/ppp.
FROM debian:trixie-slim

RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      openfortivpn ppp microsocks tinyproxy socat tini iproute2 ca-certificates kmod \
 && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /entrypoint.sh
RUN sed -i 's/\r$//' /entrypoint.sh && chmod +x /entrypoint.sh

ENTRYPOINT ["/usr/bin/tini", "--", "/entrypoint.sh"]

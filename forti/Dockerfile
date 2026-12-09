# Túnel de VPN de cliente isolado num container (Alpine, imagem pequena).
#   TIPO=forti-ssl        VPN SSL do FortiGate com usuário + senha (+ FortiToken): openfortivpn
#   TIPO=forti-ssl-sso    VPN SSL do FortiGate com login SSO (SAML): openfortivpn --cookie-on-stdin;
#                         o login é feito fora (SAP MCP Hub) e chega aqui como o cookie SVPNCOOKIE
#   TIPO=forti-ipsec-sso  IPsec IKEv2 do FortiGate com login SSO (SAML): strongSwan; o login no
#                         navegador é feito fora (SAP MCP Hub) e chega aqui como UID + token
#   TIPO=cisco-anyconnect Cisco AnyConnect/Secure Client (ASA/FTD) com login SSO (SAML): openconnect;
#                         o login também é feito fora e chega aqui como o cookie da sessão
#   TIPO=cisco-senha      Cisco AnyConnect/Secure Client com usuário + senha (+ segundo fator, ex.
#                         DUO): openconnect --protocol=anyconnect
#   TIPO=paloalto-gp      Palo Alto GlobalProtect com usuário + senha: openconnect --protocol=gp
# Em todos: microsocks (SOCKS5) e tinyproxy (HTTP) expõem a rede do cliente, e o socat repassa
# portas fixas (SAP GUI 32NN, RFC 33NN) para quem não fala proxy.
# kmod (modprobe) é usado só pelo container auxiliar que carrega ppp_async / esp4 no kernel do
# Docker Desktop; o container do túnel roda só com NET_ADMIN (+ /dev/ppp na VPN SSL, /dev/net/tun
# no Cisco e no GlobalProtect).

# openfortivpn e microsocks não têm pacote no Alpine estável: compilados aqui, em versões fixas.
FROM alpine:3.22 AS build
RUN apk add --no-cache build-base autoconf automake pkgconf openssl-dev ppp-daemon git
ARG OPENFORTIVPN=v1.23.1
ARG MICROSOCKS=v1.0.5
RUN git clone --depth 1 -b "$OPENFORTIVPN" https://github.com/adrienverge/openfortivpn /src/openfortivpn \
 && cd /src/openfortivpn && ./autogen.sh \
 && ./configure --prefix=/usr --sysconfdir=/etc --with-pppd=/usr/sbin/pppd \
 && make -j"$(nproc)" && make install DESTDIR=/out
RUN git clone --depth 1 -b "$MICROSOCKS" https://github.com/rofl0r/microsocks /src/microsocks \
 && make -C /src/microsocks && install -D -m 0755 /src/microsocks/microsocks /out/usr/bin/microsocks

FROM alpine:3.22
# coreutils e sed do GNU: o entrypoint usa "tail --pid" e "sed -u", que o busybox não tem
RUN apk add --no-cache ppp-daemon libssl3 strongswan tinyproxy socat iproute2 tini kmod \
      coreutils sed ca-certificates openconnect vpnc
COPY --from=build /out/ /
COPY entrypoint.sh forti-sso.sh ipsec-sso.sh cisco.sh cisco-senha.sh gp.sh cisco-rota.sh proxies.sh /
RUN sed -i 's/\r$//' /entrypoint.sh /forti-sso.sh /ipsec-sso.sh /cisco.sh /cisco-senha.sh /gp.sh /cisco-rota.sh /proxies.sh \
 && chmod +x /entrypoint.sh /forti-sso.sh /ipsec-sso.sh /cisco.sh /cisco-senha.sh /gp.sh /cisco-rota.sh

ENTRYPOINT ["/sbin/tini", "--", "/entrypoint.sh"]

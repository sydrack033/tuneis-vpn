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
# openconnect novo SO para o cisco-senha, em /opt/openconnect (estatico na libopenconnect: nao
# mexe no openconnect 9.12 do pacote, que o cisco.sh e o gp.sh continuam usando). O 9.12 assina o
# STRAP do Cisco com o "tls-unique" do TLS 1.2 mesmo quando o gateway fala TLS 1.3, e o ASA recusa
# o tunel: login aceito e "CONNECT 401 / Cookie was rejected" (corrigido no commit 94e0b16,
# issue #659 do openconnect; medido num ASA de cliente em 09.12.2026).
ARG OPENCONNECT=v9.21
RUN apk add --no-cache libtool libxml2-dev zlib-dev lz4-dev linux-headers gettext-dev \
 && git clone --depth 1 -b "$OPENCONNECT" https://gitlab.com/openconnect/openconnect.git /src/openconnect \
 && cd /src/openconnect && ./autogen.sh \
 && ./configure --prefix=/opt/openconnect --disable-shared --disable-nls --without-gnutls \
      --with-vpnc-script=/etc/vpnc/vpnc-script --without-libproxy --without-stoken \
      --without-libpcsclite --without-libpskc \
 && make -j"$(nproc)" openconnect \
 && install -D -m 0755 openconnect /out/opt/openconnect/openconnect

FROM alpine:3.22
# coreutils e sed do GNU: o entrypoint usa "tail --pid" e "sed -u", que o busybox não tem
RUN apk add --no-cache ppp-daemon libssl3 strongswan tinyproxy socat iproute2 tini kmod \
      coreutils sed ca-certificates openconnect vpnc
COPY --from=build /out/ /
COPY entrypoint.sh forti-sso.sh ipsec-sso.sh cisco.sh cisco-senha.sh gp.sh cisco-rota.sh proxies.sh /
RUN sed -i 's/\r$//' /entrypoint.sh /forti-sso.sh /ipsec-sso.sh /cisco.sh /cisco-senha.sh /gp.sh /cisco-rota.sh /proxies.sh \
 && chmod +x /entrypoint.sh /forti-sso.sh /ipsec-sso.sh /cisco.sh /cisco-senha.sh /gp.sh /cisco-rota.sh

ENTRYPOINT ["/sbin/tini", "--", "/entrypoint.sh"]

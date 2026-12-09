# tuneis-vpn

Túneis de VPN por cliente, cada um isolado num container do Docker. Feito para quem dá suporte
SAP a vários clientes e precisa da VPN de cada um sem trocar a do Windows a toda hora.

- A VPN do cliente roda **dentro do container**. A internet do Windows não passa por ela, e dá
  para ter vários clientes no ar ao mesmo tempo.
- No Windows cada túnel aparece só como portas em `127.0.0.1`:
  - **proxy SOCKS5** (navegador, Eclipse) e **proxy HTTP** (`HTTP_PROXY` / `HTTPS_PROXY`);
  - um **repasse TCP por sistema SAP**: no SAP Logon, servidor `127.0.0.1` e a instância do
    repasse; no RFC, `ashost 127.0.0.1` e o `sysnr`.
- Cinco tipos de VPN, na mesma imagem (Alpine, ~60 MB):
  - **VPN SSL com usuário + senha** (+ FortiToken por push ou código), pelo
    [openfortivpn](https://github.com/adrienverge/openfortivpn): `TIPO=forti-ssl`;
  - **VPN SSL com login SSO** (o perfil do FortiClient com "Enable Single Sign On (SSO) for VPN
    Tunnel", que abre a página da Microsoft ou de outro provedor), pelo mesmo openfortivpn
    (`--cookie-on-stdin`): `TIPO=forti-ssl-sso`. O SAP MCP Hub faz o login numa janela dele e
    entrega ao container o cookie da sessão (`SVPNCOOKIE`). É o caminho do projeto aberto
    [openfortivpn-webview](https://github.com/gm-vm/openfortivpn-webview).
  - **IPsec IKEv2 com login SSO no navegador** (o "SAML" do FortiClient), pelo
    [strongSwan](https://www.strongswan.org/): `TIPO=forti-ipsec-sso`. O login acontece no
    navegador e o token chega ao container; quem faz isso é o SAP MCP Hub (o `tunel.ps1` só
    mostra o estado, o log e desliga). O método de login segue o que o FortiClient faz, como
    mapeado pelos projetos abertos [archway-vpn](https://github.com/swolley/archway-vpn) e
    [fortigate-saml-vpn](https://github.com/quincampoix/fortigate-saml-vpn): não é um protocolo
    documentado pela Fortinet.
  - **Cisco AnyConnect / Secure Client (ASA ou FTD) com login SSO** (SAML), pelo
    [openconnect](https://www.infradead.org/openconnect/): `TIPO=cisco-anyconnect`. O SAP MCP Hub
    faz o login numa janela dele (a conta do cliente na Microsoft ou outro provedor) e entrega ao
    container o cookie da sessão da VPN. É o mesmo caminho dos projetos abertos
    [openconnect-sso](https://github.com/vlaci/openconnect-sso) e
    [openconnect-saml](https://github.com/mschabhuettl/openconnect-saml).
  - **Cisco AnyConnect / Secure Client com usuário + senha** (+ segundo fator, ex. DUO), pelo
    openconnect: `TIPO=cisco-senha`. Liga pelo SAP MCP Hub.
  - **Palo Alto GlobalProtect com usuário + senha** (+ código do segundo fator, se o gateway pedir),
    pelo [openconnect](https://www.infradead.org/openconnect/globalprotect.html) (`--protocol=gp`):
    `TIPO=paloalto-gp`. Liga pelo SAP MCP Hub.

O [SAP MCP Hub](https://github.com/sydrack033/sap-mcp-hub) é a tela deste projeto: aponte o Hub
para esta pasta e cada cliente ganha um toggle liga/desliga. O `tunel.ps1` faz o mesmo pela linha
de comando, e os dois mexem no mesmo container.

## Precisa de

- Windows 10/11 com **Docker Desktop** (backend WSL2). A imagem é montada na primeira conexão:
  cerca de 1 minuto e 160 MB, uma vez só.
- Nada mais: sem FortiClient e sem instalar nada no Windows além do Docker.

## Instalar

```powershell
git clone https://github.com/sydrack033/tuneis-vpn "$HOME\tuneis-vpn"
```

Sem git: baixe o ZIP em **Code › Download ZIP** e extraia em `%USERPROFILE%\tuneis-vpn`.

No SAP MCP Hub: **Configurações › Túneis de VPN**. A pasta `%USERPROFILE%\tuneis-vpn` é achada
sozinha. Em outro lugar, use **Procurar…**.

## Um túnel por cliente

Cada túnel é um arquivo `clientes\<nome>.env`. O jeito fácil é o Hub: tela do cliente › **Túnel VPN
› Novo túnel**. À mão, copie `clientes\exemplo.env.modelo` para `clientes\<nome>.env` e troque:

| Campo | De onde vem |
|---|---|
| `VPN_GATEWAY`, `VPN_PORT` | o perfil do cliente no FortiClient |
| `VPN_USER` | o seu usuário da VPN do cliente |
| `VPN_TRUSTED_CERT` | só se o certificado do gateway não for de CA pública (veja abaixo) |
| `SOCKS_PORT`, `HTTP_PORT` | portas livres no seu Windows, diferentes das dos outros túneis |
| `REPASSE` | um por sistema: `porta_local host:porta  # SID` (GUI 32NN, RFC 33NN) |
| `HOST` | opcional, um por servidor que o DNS da VPN não resolve (o cliente manda pôr no hosts do Windows): `IP nome [outro_nome...]` (SAP MCP Hub 1.0.49+) |

A senha **nunca** fica no `.env`. Ela é digitada na hora de ligar. No Hub dá para guardá-la cifrada
pelo Windows, e no `tunel.ps1` com `senha <nome>`.

**IPsec com login SSO** (`TIPO=forti-ipsec-sso`): no lugar de `VPN_USER`/`VPN_PORT`/certificado,
`VPN_SSO_PORT` (a "SSO port" do perfil no FortiClient, normalmente 1001) e `VPN_LOCALID` (o
"Local ID" do perfil, se houver). A chave pré-compartilhada (PSK) vem da TI do cliente e fica
cifrada no Hub, nunca no `.env`. Ao ligar, o Hub abre o login no seu navegador e o túnel sobe sozinho.

**VPN SSL com login SSO** (`TIPO=forti-ssl-sso`): `VPN_GATEWAY` (o "Remote Gateway" do perfil, sem
`https://`) e `VPN_PORT` (normalmente 443). Sem usuário nem senha no `.env`: o login é numa janela
do Hub. O certificado só vai em `VPN_TRUSTED_CERT` se o gateway não usar CA pública.

**Cisco com login SSO** (`TIPO=cisco-anyconnect`): `VPN_GATEWAY` (o endereço do servidor no Cisco
Secure Client, sem `https://`) e `VPN_PORT` (normalmente 443). Sem usuário nem senha no `.env`: o
login é numa janela do Hub. O certificado só vai em `VPN_TRUSTED_CERT` se o gateway não usar CA
pública. Gateway que pede usuário e senha no próprio Cisco é o tipo abaixo.

**Cisco com usuário e senha** (`TIPO=cisco-senha`): `VPN_GATEWAY` (o endereço do servidor no Cisco
Secure Client, sem `https://`), `VPN_PORT` (443) e `VPN_USER`. `VPN_GRUPO` é o "UserGroup" do perfil
XML do Cisco (vai no fim da URL, como o cliente da Cisco faz); vazio se o perfil não tiver. A senha é
digitada no Hub na hora de ligar. Segundo fator: push no celular não precisa de nada (o gateway espera
a aprovação); o código só é mandado se o gateway pedir depois da senha. Senha recusada não é reenviada:
o script segura o código e derruba a conexão ao ver "Login failed", em vez de deixar o openconnect
mandar o código como se fosse outra senha (uma tentativa a mais contra o bloqueio da conta).
Certificado só para gateway fora de CA pública, no formato `pin-sha256:...`. Checagem de postura
(HostScan) não é feita: gateway que exige recusa.

**GlobalProtect** (`TIPO=paloalto-gp`): `VPN_GATEWAY` é o portal (no app: Configurações › Geral ›
Portal), `VPN_PORT` (443) e `VPN_USER`. A senha é digitada no Hub na hora de ligar; o código do segundo
fator só se o gateway pedir depois da senha (push no celular não precisa). Certificado só para portal
fora de CA pública, e aqui no formato `pin-sha256:...` (o botão Ler do gateway do Hub traz).
`VPN_GRUPO` (opcional) escolhe o gateway pelo nome quando o portal oferece vários. O relatório de
máquina (HIP) não é enviado: gateway que exige HIP pode recusar ou limitar o acesso.

**Certificado:** gateway com certificado de fábrica do FortiGate (não é de CA pública) recusa a
primeira conexão e mostra o SHA-256 dele. Confira o valor com a TI do cliente e cole em
`VPN_TRUSTED_CERT`. O Hub lê esse valor do gateway com um botão.

## Pela linha de comando

```powershell
.\tunel.ps1 status
.\tunel.ps1 subir acme          # pede a senha e o código do token; mostra as portas no final
.\tunel.ps1 navegador acme      # Chrome/Edge com perfil próprio, saindo pela VPN
.\tunel.ps1 testar acme sapdev.acme.example 3200
.\tunel.ps1 log acme
.\tunel.ps1 descer acme
```

## Problemas comuns

| Sintoma | O que fazer |
|---|---|
| Docker Desktop não abre ou fecha com erro de `engine.sock` / "Não é possível o acesso ao arquivo" | Feche o Docker e abra pelo menu Iniciar (não a partir de um terminal de outro app). Se não resolver, renomeie `%LOCALAPPDATA%\Docker\run` e `%LOCALAPPDATA%\docker-secrets-engine` e abra de novo. **Não** use "Reset to factory defaults" |
| "O kernel do Docker recusou o PPP" | Ligue de novo: o `ppp_async` é carregado a cada conexão. Se repetir, reinicie o Docker Desktop |
| "O certificado do gateway mudou" | Confirme o novo valor com a TI do cliente e troque `VPN_TRUSTED_CERT` |
| "Usuário, senha ou código recusados" | Confira antes de tentar de novo: tentativas erradas contam para o bloqueio do usuário no gateway |
| Nome do servidor não responde, mas o IP sim | O DNS da VPN não resolve esse nome (às vezes nem no FortiClient: o cliente manda pôr no hosts do Windows). Ponha uma linha `HOST=IP nome` no `.env` e ligue de novo; o nome continua no `REPASSE` |
| Porta já em uso | Outro túnel ou programa usa a porta: troque no `.env` ou desligue o outro |

## Como funciona

- `forti\Dockerfile` + `forti\entrypoint.sh`: Debian + openfortivpn + microsocks (SOCKS) +
  tinyproxy (HTTP) + socat (repasses). Os proxies escutam só no lado do Docker: ninguém da rede do
  cliente usa o container como proxy.
- `forti\IMAGEM`: a etiqueta da imagem. O `tunel.ps1` e o Hub leem esse arquivo. Mudou algo em
  `forti\`, suba a etiqueta (ex.: `tunel-forti:4`) e os dois reconstroem a imagem na próxima conexão.
- A senha chega ao container por um arquivo em `segredos\` restrito ao seu usuário do Windows,
  montado só para leitura e apagado assim que o gateway aceita. O código do FortiToken vai só
  naquela conexão.
- Nos tipos de login SSO (`forti-ssl-sso`, `forti-ipsec-sso`, `cisco-anyconnect`) não há senha: o
  mesmo arquivo leva o token ou o cookie do login, de uso único, e é apagado assim que o container lê.
- O container da VPN SSL (`forti-ssl`, `forti-ssl-sso`) roda com `NET_ADMIN` + `/dev/ppp`. O
  `ppp_async` é carregado por um container auxiliar `--privileged` de vida curta, porque o kernel
  do Docker Desktop vem sem ele.

## O que nunca entra no repositório

`clientes\*.env`, `segredos\` e logs estão no `.gitignore`. Antes de mandar mudança, confira que
nenhum gateway, host, IP, usuário ou certificado de cliente foi parar em `forti\`, no `tunel.ps1`
ou nos `.md`.

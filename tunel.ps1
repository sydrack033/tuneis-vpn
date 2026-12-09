<#
.SYNOPSIS
  Túneis de VPN por cliente. Cada VPN roda isolada num container Docker e aparece
  no Windows só como portas locais (proxy SOCKS/HTTP e repasses para o SAP GUI).
  A internet do Windows não passa pela VPN.

.EXAMPLE
  .\tunel.ps1 status                      # estado de todos os clientes
  .\tunel.ps1 subir acme                  # conecta a VPN da ACME (pede senha e token)
  .\tunel.ps1 navegador acme              # abre um Chrome/Edge que sai pela VPN da ACME
  .\tunel.ps1 navegador acme https://host:44300/sap/bc/ui2/flp
  .\tunel.ps1 testar acme sapdev.acme.example 3200
  .\tunel.ps1 log acme
  .\tunel.ps1 descer acme
  .\tunel.ps1 senha acme                  # (opcional) guarda a senha em segredos\acme.senha
  .\tunel.ps1 esquecer-senha acme
  .\tunel.ps1 construir                   # reconstrói a imagem do container
#>
param(
    [Parameter(Position = 0)]
    [ValidateSet('status', 'subir', 'descer', 'navegador', 'testar', 'log', 'senha', 'esquecer-senha', 'construir', 'ajuda')]
    [string]$Acao = 'status',
    [Parameter(Position = 1)][string]$Cliente,
    [Parameter(Position = 2)][string]$Alvo,
    [Parameter(Position = 3)][int]$Porta
)

$ErrorActionPreference = 'Stop'
$Raiz = $PSScriptRoot
# A etiqueta da imagem fica em forti\IMAGEM, e o SAP MCP Hub lê o mesmo arquivo.
# Mudou algo em forti\, suba a etiqueta lá: script e Hub reconstroem juntos.
$Imagem = 'tunel-forti:3'
$ArqImagem = Join-Path $Raiz 'forti\IMAGEM'
if (Test-Path $ArqImagem) {
    $lida = Get-Content $ArqImagem | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 1
    if ($lida -cmatch '^[a-z0-9][a-z0-9._/-]*(:[A-Za-z0-9._-]+)?$') { $Imagem = $lida }
}
$DirClientes = Join-Path $Raiz 'clientes'
$DirSegredos = Join-Path $Raiz 'segredos'

# ---------------------------------------------------------------- utilitários

function Invoke-Docker {
    # Chama o docker sem que o stderr vire erro do PowerShell 5.1,
    # lendo a saída como UTF-8 (senão acentos viram "t├║nel").
    param([string[]]$Argumentos)
    $ErrorActionPreference = 'Continue'
    $encAnterior = $null
    try { $encAnterior = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch { }
    try {
        $saida = & docker @Argumentos 2>&1 | ForEach-Object { "$_" }
        $codigo = $LASTEXITCODE
    } finally {
        if ($encAnterior) { try { [Console]::OutputEncoding = $encAnterior } catch { } }
    }
    [pscustomobject]@{ Codigo = $codigo; Saida = @($saida) }
}

function Get-Clientes {
    Get-ChildItem (Join-Path $DirClientes '*.env') | ForEach-Object { $_.BaseName }
}

function Read-Cliente([string]$Nome) {
    if (-not $Nome) { throw "Informe o cliente. Disponíveis: $((Get-Clientes) -join ', ')" }
    # Usa o nome como está no arquivo: "subir ACME" e "subir acme" são o mesmo túnel
    $real = Get-Clientes | Where-Object { $_ -eq $Nome } | Select-Object -First 1
    if (-not $real) { throw "Não achei o cliente '$Nome'. Disponíveis: $((Get-Clientes) -join ', ')" }
    $Nome = $real
    $arq = Join-Path $DirClientes "$Nome.env"
    $cfg = @{ Nome = $Nome; Repasses = @(); Hosts = @() }
    foreach ($linha in Get-Content $arq) {
        $l = $linha.Trim()
        if (-not $l -or $l.StartsWith('#')) { continue }
        $i = $l.IndexOf('=')
        if ($i -lt 1) { continue }
        $chave = $l.Substring(0, $i).Trim()
        $valor = $l.Substring($i + 1)
        $coment = ''
        if ($valor -match '^(.*?)\s+#\s*(.*)$') { $valor = $Matches[1]; $coment = $Matches[2] }
        $valor = $valor.Trim()
        if ($chave -eq 'REPASSE') {
            $p = $valor -split '\s+'
            if ($p.Count -ne 2) { throw "REPASSE inválido em ${arq}: '$linha'" }
            $cfg.Repasses += [pscustomobject]@{ Local = [int]$p[0]; Destino = $p[1]; Nota = $coment }
        } elseif ($chave -eq 'HOST') {
            # nome que o DNS da VPN não resolve: IP nome [outro_nome...] -> --add-host
            $p = @($valor -split '\s+' | Where-Object { $_ })
            if ($p.Count -lt 2 -or $p[0] -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { throw "HOST inválido em ${arq}: '$linha'" }
            $cfg.Hosts += [pscustomobject]@{ Ip = $p[0]; Nomes = @($p[1..($p.Count - 1)]) }
        } else {
            $cfg[$chave] = $valor
        }
    }
    $cfg
}

function Get-Estado([string]$Container) {
    $r = Invoke-Docker @('inspect', '-f', '{{.State.Status}}', $Container)
    if ($r.Codigo -ne 0) { return $null }
    ($r.Saida | Select-Object -First 1).Trim()
}

function Get-IpVpn([string]$Container) {
    # IP do túnel, ou $null enquanto ele ainda não subiu
    $r = Invoke-Docker @('logs', $Container)
    $ok = $r.Saida | Where-Object { $_ -match 'TUNEL_OK ip=(\S*)' } | Select-Object -Last 1
    if ($ok -and $ok -match 'TUNEL_OK ip=(\S*)') { return $Matches[1] }
    $null
}

function Remove-Tunel([string]$Container, [int]$Espera = 10) {
    # "stop" deixa o openfortivpn fazer logout no gateway; depois remove o container
    Invoke-Docker @('stop', '-t', "$Espera", $Container) | Out-Null
    Invoke-Docker @('rm', '-f', $Container) | Out-Null
}

function Test-Imagem {
    $r = Invoke-Docker @('image', 'inspect', $Imagem)
    if ($r.Codigo -ne 0) { Build-Imagem }
}

function Build-Imagem {
    Write-Host "Construindo a imagem $Imagem..." -ForegroundColor Cyan
    $r = Invoke-Docker @('build', '-t', $Imagem, (Join-Path $Raiz 'forti'))
    if ($r.Codigo -ne 0) { $r.Saida | Select-Object -Last 20 | Write-Host; throw 'Falha ao construir a imagem.' }
    Write-Host 'Imagem pronta.' -ForegroundColor Green
}

function Assert-SuportePpp {
    # O openfortivpn usa o PPP do kernel. No Docker Desktop (kernel do WSL2) o módulo
    # ppp_async vem descarregado e o autoload está desligado, o que dá
    # "Couldn't set tty to PPP discipline: Operation not permitted".
    # Carrega o módulo com um container auxiliar de vida curta; o container do túnel
    # continua só com NET_ADMIN. O módulo some quando o Docker Desktop reinicia,
    # por isso a checagem roda a cada "subir".
    $checar = @('run', '--rm', '--entrypoint', 'grep', $Imagem, '-qw', 'ppp', '/proc/tty/ldiscs')
    if ((Invoke-Docker $checar).Codigo -eq 0) { return }
    Write-Host 'Carregando o suporte PPP no kernel do Docker (ppp_async)...' -ForegroundColor Cyan
    $r = Invoke-Docker @('run', '--rm', '--privileged', '-v', '/lib/modules:/lib/modules:ro',
        '--entrypoint', 'modprobe', $Imagem, 'ppp_async')
    if ((Invoke-Docker $checar).Codigo -ne 0) {
        $r.Saida | Select-Object -Last 5 | Write-Host
        throw 'Não consegui carregar o ppp_async no kernel do Docker Desktop.'
    }
}

function Read-Segredo([string]$Pergunta) {
    $s = Read-Host -AsSecureString $Pergunta
    $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
    try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
}

function Write-Segredo([string]$Caminho, [string]$Texto) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $pasta = Split-Path $Caminho
    New-Item -ItemType Directory -Force -Path $pasta | Out-Null
    $ErrorActionPreference = 'Continue'
    # Primeiro a pasta: sem herança e só o seu usuário, para o arquivo já nascer fechado
    & icacls $pasta /inheritance:r /grant:r "*$($sid):(OI)(CI)F" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Não consegui restringir a pasta $pasta ao seu usuário." }
    [IO.File]::WriteAllText($Caminho, $Texto, (New-Object Text.UTF8Encoding $false))
    & icacls $Caminho /inheritance:r /grant:r "*$($sid):F" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Remove-Item $Caminho -Force -ErrorAction SilentlyContinue
        throw "Não consegui proteger $Caminho (apaguei o arquivo)."
    }
}

function Format-Log([string[]]$Linhas) {
    # Sem linhas vazias e sem o eco do prompt de senha de containers antigos
    $Linhas | ForEach-Object { $_ -replace '^VPN account password:\s*', '' } | Where-Object { $_ -notmatch '^\s*$' }
}

function Show-Resumo($cfg) {
    $c = "tunel-$($cfg.Nome)"
    $ip = Get-IpVpn $c
    Write-Host ''
    Write-Host ("Túnel {0} no ar  (IP na VPN: {1})" -f $cfg.Nome.ToUpper(), $ip) -ForegroundColor Green
    Write-Host ("  SOCKS5 : 127.0.0.1:{0}    -> .\tunel.ps1 navegador {1}" -f $cfg.SOCKS_PORT, $cfg.Nome)
    Write-Host ("  HTTP   : http://127.0.0.1:{0}  (HTTP_PROXY / HTTPS_PROXY)" -f $cfg.HTTP_PORT)
    foreach ($r in $cfg.Repasses) {
        $sid = ($r.Nota -split '\s+')[0]
        $tipo = 'outro'
        if ($r.Local -ge 3200 -and $r.Local -le 3299) { $tipo = "SAP Logon: 127.0.0.1 inst. {0:D2}" -f ($r.Local - 3200) }
        elseif ($r.Local -ge 3300 -and $r.Local -le 3399) { $tipo = "RFC: ashost 127.0.0.1 sysnr {0:D2}" -f ($r.Local - 3300) }
        Write-Host ("  {0,-5} 127.0.0.1:{1} -> {2,-34} {3}" -f $sid, $r.Local, $r.Destino, $tipo)
    }
}

function Show-FortiClientWindows($cfg) {
    $adapt = Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceDescription -match 'Fortinet' -and $_.Status -eq 'Up' }
    if (-not $adapt) {
        Write-Host ("{0,-10} FortiClient do Windows: desconectado (perfil '{1}')" -f $cfg.Nome, $cfg.PERFIL_FORTICLIENT) -ForegroundColor DarkGray
        return
    }
    $idx = @($adapt | ForEach-Object { $_.ifIndex })
    $rotas = Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $idx -contains $_.ifIndex -and @('0.0.0.0/0', '0.0.0.0/1', '128.0.0.0/1') -contains $_.DestinationPrefix }
    if ($rotas) {
        Write-Host ("{0,-10} FortiClient do Windows: CONECTADO - ATENÇÃO: túnel completo, sua internet está passando pela VPN" -f $cfg.Nome) -ForegroundColor Yellow
    } else {
        Write-Host ("{0,-10} FortiClient do Windows: conectado (só as redes do cliente; sua internet segue direto)" -f $cfg.Nome) -ForegroundColor Green
    }
}

function Find-Navegador {
    $opcoes = @(
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe"
    )
    foreach ($o in $opcoes) { if (Test-Path $o) { return $o } }
    throw 'Não achei Chrome nem Edge.'
}

function Assert-Container($cfg) {
    if ($cfg.TIPO -eq 'forcepoint-windows') { throw "$($cfg.Nome) usa o Forcepoint do Windows (não há container). Conecte por lá; o SAP MCP Hub mostra o estado." }
    if ($cfg.TIPO -notin @('forti-ssl', 'forti-ssl-sso', 'forti-ipsec-sso', 'cisco-anyconnect', 'cisco-senha', 'paloalto-gp')) {
        throw "$($cfg.Nome) usa o FortiClient do Windows (não há container). Conecte pelo FortiClient."
    }
    $c = "tunel-$($cfg.Nome)"
    if ((Get-Estado $c) -ne 'running') { throw "O túnel $($cfg.Nome) não está no ar. Rode: .\tunel.ps1 subir $($cfg.Nome)" }
    if ($null -eq (Get-IpVpn $c)) { throw "O túnel $($cfg.Nome) ainda está conectando. Veja: .\tunel.ps1 log $($cfg.Nome)" }
    $c
}

# ---------------------------------------------------------------- ações

function Invoke-Subir($cfg) {
    if ($cfg.TIPO -eq 'forcepoint-windows') {
        Write-Host "Essa VPN fica no Forcepoint do Windows: conecte por lá (perfil '$($cfg.PERFIL_FORCEPOINT)'). O SAP MCP Hub mostra o IP virtual e os destinos."
        return
    }
    if ($cfg.TIPO -eq 'forticlient-windows') {
        Show-FortiClientWindows $cfg
        Write-Host "Essa VPN fica no FortiClient do Windows: conecte por lá (perfil '$($cfg.PERFIL_FORTICLIENT)')."
        return
    }
    if ($cfg.TIPO -in @('forti-ssl-sso', 'forti-ipsec-sso', 'cisco-anyconnect', 'cisco-senha', 'paloalto-gp')) {
        # login SSO (VPN SSL ou IPsec do FortiGate, Cisco), Cisco com senha e GlobalProtect: quem liga é o SAP MCP Hub
        Write-Host "$($cfg.Nome.ToUpper()) liga pelo SAP MCP Hub (tela do cliente > Túnel VPN). Status, log, testar e descer funcionam por aqui."
        return
    }
    if (-not $cfg.VPN_USER) { throw "Preencha VPN_USER em clientes\$($cfg.Nome).env" }
    $c = "tunel-$($cfg.Nome)"
    $estado = Get-Estado $c
    if ($estado -eq 'running') {
        if ($null -ne (Get-IpVpn $c)) { Write-Host 'Já está no ar.'; Show-Resumo $cfg; return }
        Write-Host 'Havia uma conexão anterior pela metade; recomeçando.' -ForegroundColor Yellow
    }
    if ($estado) { Remove-Tunel $c 5 }
    # Senha temporária que sobrou de uma execução interrompida (janela fechada no meio).
    # Também pode ser uma pasta vazia: o Docker recria assim o caminho montado que já foi apagado.
    Get-ChildItem $DirSegredos -Filter (".{0}.*.tmp" -f $cfg.Nome) -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddMinutes(-5) } |
        Remove-Item -Force -Recurse -ErrorAction SilentlyContinue
    Test-Imagem
    Assert-SuportePpp

    $salva = Join-Path $DirSegredos "$($cfg.Nome).senha"
    $senha = $null
    if (Test-Path $salva) {
        Write-Host "Usando a senha guardada em segredos\$($cfg.Nome).senha"
    } else {
        $senha = Read-Segredo ("Senha da VPN {0} (usuário {1})" -f $cfg.Nome.ToUpper(), $cfg.VPN_USER)
        if (-not $senha) { throw 'Senha vazia.' }
    }
    $otp = (Read-Host 'Código do FortiToken (Enter só se a conta não usa token ou se você aprova pelo push no celular)') -replace '\s', ''

    $forwards = ($cfg.Repasses | ForEach-Object { "{0}={1}" -f $_.Local, $_.Destino }) -join ' '
    $a = @('run', '-d', '--name', $c, '--hostname', $c,
        '--cap-add', 'NET_ADMIN', '--device', '/dev/ppp',
        '-p', "127.0.0.1:$($cfg.SOCKS_PORT):1080",
        '-p', "127.0.0.1:$($cfg.HTTP_PORT):8888")
    foreach ($r in $cfg.Repasses) { $a += @('-p', ("127.0.0.1:{0}:{0}" -f $r.Local)) }
    foreach ($h in $cfg.Hosts) { foreach ($n in $h.Nomes) { $a += @('--add-host', ("{0}:{1}" -f $n, $h.Ip)) } }
    $a += @('-e', "VPN_GATEWAY=$($cfg.VPN_GATEWAY)",
        '-e', "VPN_PORT=$($cfg.VPN_PORT)",
        '-e', "VPN_USER=$($cfg.VPN_USER)",
        '-e', "VPN_TRUSTED_CERT=$($cfg.VPN_TRUSTED_CERT)",
        '-e', "FORWARDS=$forwards")
    if ($otp) { $a += @('-e', "VPN_OTP=$otp") }

    $temp = $null
    $resultado = $null
    $concluido = $false
    try {
        # A senha digitada vai para um arquivo que só o seu usuário lê. O container lê esse
        # arquivo no primeiro segundo, e ele é apagado assim que o openfortivpn fala com o gateway.
        $arqSenha = $salva
        if ($senha) {
            $temp = Join-Path $DirSegredos (".{0}.{1}.tmp" -f $cfg.Nome, $PID)
            Write-Segredo $temp $senha
            $senha = $null
            $arqSenha = $temp
        }
        $r = Invoke-Docker ($a + @('-v', "$($arqSenha):/run/segredos/senha:ro", $Imagem))
        if ($r.Codigo -ne 0) { $r.Saida | Write-Host; throw 'O docker recusou subir o container.' }

        Write-Host "Conectando $($cfg.Nome.ToUpper())... (se o FortiToken mandar push, aprove no celular)" -ForegroundColor Cyan
        $vistas = 0
        $limite = (Get-Date).AddSeconds(200)
        while ((Get-Date) -lt $limite -and -not $resultado) {
            Start-Sleep -Seconds 2
            $linhas = @((Invoke-Docker @('logs', $c)).Saida)
            $rodando = (Get-Estado $c) -eq 'running'
            if ($temp -and (-not $rodando -or $linhas -match 'Connected to gateway|TUNEL_')) {
                Remove-Item $temp -Force -ErrorAction SilentlyContinue
                $temp = $null
            }
            if ($linhas.Count -gt $vistas) {
                Format-Log ($linhas[$vistas..($linhas.Count - 1)]) | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
                $vistas = $linhas.Count
            }
            # Falha primeiro: um túnel que sobe e cai em seguida tem TUNEL_OK e TUNEL_CAIU
            if ($linhas -match 'TUNEL_FALHOU|TUNEL_CAIU' -or -not $rodando) { $resultado = 'falhou' }
            elseif ($linhas -match 'TUNEL_OK') { $resultado = 'ok' }
        }
        $concluido = $true
    } finally {
        if ($temp -and (Test-Path $temp)) { Remove-Item $temp -Force -ErrorAction SilentlyContinue }
        # Interrompido (Ctrl+C ou erro): não deixa uma conexão pela metade rodando
        if (-not $concluido) { Remove-Tunel $c 5 }
    }

    if ($resultado -eq 'ok') { Show-Resumo $cfg; return }
    if (-not $resultado) { Invoke-Docker @('stop', '-t', '10', $c) | Out-Null }

    $todas = (Invoke-Docker @('logs', $c)).Saida -join "`n"
    Write-Host ''
    Write-Host 'O túnel não subiu.' -ForegroundColor Red
    if ($todas -match 'PPP discipline|pppd: An immediately fatal') {
        Write-Host 'O kernel do Docker recusou o PPP. Rode de novo: o script recarrega o ppp_async.' -ForegroundColor Yellow
    } elseif ($todas -match 'arquivo de senha ausente') {
        Write-Host 'O container não recebeu a senha (o Docker não conseguiu ler o arquivo em segredos).' -ForegroundColor Yellow
    } elseif ($todas -match 'No token specified|No OTP specified') {
        Write-Host 'O gateway pediu o código do FortiToken e nenhum foi digitado (essa conta não usa push). Rode de novo e digite o código.' -ForegroundColor Yellow
    } elseif ($todas -match 'trusted-cert\s+([0-9a-f]{64})') {
        Write-Host "O certificado do gateway mudou. Novo valor: $($Matches[1])" -ForegroundColor Yellow
        Write-Host "Se conferir com a TI do cliente, troque VPN_TRUSTED_CERT em clientes\$($cfg.Nome).env."
    } elseif ($todas -match 'Could not authenticate|authentication failed|Permission denied|Invalid credentials|login failed') {
        Write-Host 'Usuário, senha ou código do token recusados pelo gateway.' -ForegroundColor Yellow
    } elseif ($todas -match 'Could not resolve|Could not connect|Connection refused|timed out') {
        Write-Host 'Não consegui falar com o gateway (rede, DNS ou firewall).' -ForegroundColor Yellow
    } elseif ($todas -match 'caiu logo depois de subir|TUNEL_CAIU') {
        Write-Host 'O túnel chegou a subir, mas caiu em seguida (o motivo está nas linhas acima).' -ForegroundColor Yellow
    } elseif (-not $resultado -or $todas -match 'tempo esgotado') {
        Write-Host 'Tempo esgotado esperando o túnel (o push do FortiToken precisa ser aprovado em até 3 minutos).' -ForegroundColor Yellow
    }
    Write-Host "Log completo: .\tunel.ps1 log $($cfg.Nome)"
}

function Invoke-Descer($cfg) {
    if ($cfg.TIPO -eq 'forcepoint-windows') { Write-Host 'Essa VPN fica no Forcepoint do Windows: desconecte por lá.'; return }
    if ($cfg.TIPO -notin @('forti-ssl', 'forti-ssl-sso', 'forti-ipsec-sso', 'cisco-anyconnect', 'cisco-senha', 'paloalto-gp')) { Write-Host 'Essa VPN fica no FortiClient do Windows: desconecte por lá.'; return }
    $c = "tunel-$($cfg.Nome)"
    if (-not (Get-Estado $c)) { Write-Host 'Já estava desligado.'; return }
    Remove-Tunel $c 15
    Write-Host "Túnel $($cfg.Nome) desligado." -ForegroundColor Green
}

function Invoke-Status {
    foreach ($nome in Get-Clientes) {
        $cfg = Read-Cliente $nome
        if ($cfg.TIPO -eq 'forticlient-windows') { Show-FortiClientWindows $cfg; continue }
        if ($cfg.TIPO -eq 'forcepoint-windows') { Write-Host ("{0,-10} Forcepoint do Windows: IP virtual e destinos no SAP MCP Hub" -f $nome) -ForegroundColor DarkGray; continue }
        $estado = Get-Estado "tunel-$nome"
        $ip = $null
        if ($estado -eq 'running') { $ip = Get-IpVpn "tunel-$nome" }
        if ($estado -eq 'running' -and $null -ne $ip) {
            Write-Host ("{0,-10} container: NO AR   IP {1}   SOCKS 127.0.0.1:{2}   HTTP 127.0.0.1:{3}   {4} repasses" -f `
                    $nome, $ip, $cfg.SOCKS_PORT, $cfg.HTTP_PORT, $cfg.Repasses.Count) -ForegroundColor Green
        } elseif ($estado -eq 'running') {
            Write-Host ("{0,-10} container: conectando (esperando o gateway ou o push do FortiToken)" -f $nome) -ForegroundColor Cyan
        } elseif ($estado) {
            Write-Host ("{0,-10} container: parado ({1}) - veja .\tunel.ps1 log {0}" -f $nome, $estado) -ForegroundColor Yellow
        } else {
            Write-Host ("{0,-10} container: desligado" -f $nome) -ForegroundColor DarkGray
        }
    }
}

function Invoke-Navegador($cfg) {
    Assert-Container $cfg | Out-Null
    $exe = Find-Navegador
    $perfil = Join-Path $env:LOCALAPPDATA "TuneisVPN\navegador-$($cfg.Nome)"
    New-Item -ItemType Directory -Force -Path $perfil | Out-Null
    $a = @("--user-data-dir=`"$perfil`"", "--proxy-server=socks5://127.0.0.1:$($cfg.SOCKS_PORT)",
        '--no-first-run', '--no-default-browser-check')
    if ($Alvo) { $a += $Alvo }
    Start-Process -FilePath $exe -ArgumentList $a
    Write-Host ("Navegador do cliente {0} aberto (perfil próprio, saindo pela VPN dele)." -f $cfg.Nome.ToUpper())
}

function Invoke-Testar($cfg) {
    $c = Assert-Container $cfg
    if (-not $Alvo -or -not $Porta) { throw "Uso: .\tunel.ps1 testar $($cfg.Nome) <host> <porta>" }
    $r = Invoke-Docker @('exec', $c, 'socat', '-T5', '/dev/null', "TCP:$($Alvo):$Porta,connect-timeout=5")
    if ($r.Codigo -eq 0) { Write-Host "OK: $($Alvo):$Porta responde pela VPN $($cfg.Nome)." -ForegroundColor Green }
    else { Write-Host "Sem resposta de $($Alvo):$Porta pela VPN $($cfg.Nome)." -ForegroundColor Yellow; $r.Saida | Select-Object -Last 3 | Write-Host }
}

function Invoke-Log($cfg) {
    $c = "tunel-$($cfg.Nome)"
    if (-not (Get-Estado $c)) { Write-Host 'Não há container desse cliente.'; return }
    Format-Log (Invoke-Docker @('logs', '--tail', '80', $c)).Saida | Write-Host
}

function Invoke-Senha($cfg) {
    if ($cfg.TIPO -in @('forti-ssl-sso', 'forti-ipsec-sso', 'cisco-anyconnect', 'cisco-senha', 'paloalto-gp')) { throw 'Essa VPN liga pelo SAP MCP Hub: a senha fica lá (cifrada), não aqui.' }
    if ($cfg.TIPO -ne 'forti-ssl') { throw 'Essa VPN usa o FortiClient do Windows; a senha fica com ele.' }
    $arq = Join-Path $DirSegredos "$($cfg.Nome).senha"
    Write-Segredo $arq (Read-Segredo ("Senha da VPN {0} para guardar" -f $cfg.Nome.ToUpper()))
    Write-Host "Senha guardada em segredos\$($cfg.Nome).senha (só o seu usuário lê). Para apagar: .\tunel.ps1 esquecer-senha $($cfg.Nome)"
}

function Invoke-EsquecerSenha($cfg) {
    $arq = Join-Path $DirSegredos "$($cfg.Nome).senha"
    if (Test-Path $arq) { Remove-Item $arq -Force; Write-Host 'Senha apagada.' } else { Write-Host 'Não havia senha guardada.' }
}

# ---------------------------------------------------------------- principal

switch ($Acao) {
    'status' { Invoke-Status }
    'construir' { Build-Imagem }
    'ajuda' { Get-Help $PSCommandPath -Examples }
    default {
        $cfg = Read-Cliente $Cliente
        switch ($Acao) {
            'subir' { Invoke-Subir $cfg }
            'descer' { Invoke-Descer $cfg }
            'navegador' { Invoke-Navegador $cfg }
            'testar' { Invoke-Testar $cfg }
            'log' { Invoke-Log $cfg }
            'senha' { Invoke-Senha $cfg }
            'esquecer-senha' { Invoke-EsquecerSenha $cfg }
        }
    }
}

# MotoBridge

App próprio de navegação e telemetria para o painel BLE da Shineray Urban 150, usando um
protocolo binário reverso-projetado (chamado aqui de "ECP") a partir da captura do
tráfego real do painel. Conecta por BLE, autentica com o mesmo handshake observado na
captura, manda navegação turn-by-turn (MapKit) e mostra a telemetria da moto no celular.
Framing, comandos e frames de exemplo estão documentados nos comentários de
`Sources/MotoBridgeProtocol/`.

> Esta pasta é a única parte pensada pra virar repositório Git. O material bruto da
> engenharia reversa (relatório detalhado, fontes decompiladas, log de captura BLE) fica
> fora dela de propósito — não deve ser publicado.

## Estrutura

```
MotoBridge/
├── Package.swift                  # pacote Swift puro (compila em Linux/macOS, sem CoreBluetooth)
├── Sources/MotoBridgeProtocol/        # framing ECP, comandos, handshake, navegação, telemetria
├── Tests/MotoBridgeProtocolTests/     # testes de regressão com os 7 frames reais capturados
├── iOSApp/                        # camada CoreBluetooth/MapKit/SwiftUI (só compila com Xcode/iOS)
│   ├── BLEManager.swift           # conexão BLE, handshake, envio/recebimento de frames
│   ├── NavigationManager.swift    # MapKit -> COMMAND_NAVIGATE
│   ├── TelemetryStore.swift       # COMMAND_VAN_REALTIME -> dados pra UI
│   ├── ContentView.swift          # UI (conexão / navegação / telemetria)
│   └── MotoBridgeApp.swift      # entry point
├── project.yml                    # gera o .xcodeproj via XcodeGen (não precisa clicar no Xcode)
├── .github/workflows/build.yml    # CI: testa o protocolo + compila o app iOS na nuvem
└── fastlane/Fastfile              # esqueleto pra gerar um .ipa assinado via CI
```

## O que já funciona vs. o que é palpite

| Parte | Status |
|---|---|
| Framing/checksum ECP, handshake (cmd 48/80) | Validado byte a byte contra captura real |
| Ponte WiFi do modo mirror (cmd 82/83) | Validado contra captura real |
| `BLEManager` (scan/connect/handshake/send/receive) | Implementado, segue o fluxo validado |
| `NavigationManager` (MapKit → cmd 20) | Implementado, mas o layout do payload do cmd 20 e o significado de `crossCode` **nunca foram confirmados** contra tráfego real — provável que os ícones no painel saiam errados até calibrar |
| `TelemetryStore` (cmd 50) | Implementado com parser "ingênuo" (1 byte por campo) — **layout real não confirmado**, valores exibidos são só pra depuração |

## Limitações da plataforma (iPhone) — leia antes de esperar demais do MVP

Como o dispositivo escolhido é o iPhone pessoal, e não um Android dedicado, duas coisas
que talvez pareçam simples não são possíveis do jeito que você imaginou:

1. **Ler dados do Google Maps/Waze enquanto eles navegam** (pra espelhar a rota deles no
   painel) não é possível no iOS. No Android isso seria viável via `AccessibilityService`
   (é como apps de espelhamento de notificação leem a tela de outros apps), mas o iOS não
   tem equivalente — nenhum app terceiro consegue ler o conteúdo de outro app rodando.
   Esse caminho está fechado independente de quanto esforço a gente colocar. A alternativa
   real é o app calcular a própria rota (MapKit, que é o que `NavigationManager` já faz),
   ou — se um dia quiser — usar a *API* do Google Maps/Waze pra pedir uma rota (não pra ler
   a tela deles), que é uma implementação bem diferente e pode ser adicionada depois como
   fonte alternativa de rota dentro do próprio app.
2. **CarPlay de verdade** (aparecer como app oficial na tela do carro/moto) exige um
   entitlement especial da Apple que só é concedido pra apps que integram com hardware
   CarPlay certificado — não é algo que dá pra habilitar sozinho pra um painel DIY. Por
   isso o app conversa com o painel via BLE direto (como o app original do fabricante do painel fazia),
   não via CarPlay.

Ou seja: o MVP atual (BLE + MapKit + telemetria) é o caminho realista dentro do que o iOS
permite. Se um dia trocar pra um Android dedicado só pra moto, aí sim dá pra reconsiderar
ler Google Maps/Waze diretamente.

## Build sem Mac próprio

Compilar um app iOS exige o Xcode, que só roda em macOS — isso é uma exigência da Apple,
não algo que dá pra contornar. Mas isso não significa que você precisa comprar um Mac.
Três caminhos, do mais simples ao mais flexível:

### 1. CI na nuvem (já configurado neste projeto, recomendado)

O `.github/workflows/build.yml` já compila o app inteiro num runner macOS hospedado pela
GitHub, de graça (dentro da cota gratuita de Actions). Basta subir esta pasta pra um
repositório no GitHub — a cada push, o job `build-ios` já confirma que o app compila,
sem você tocar em nenhum Mac. Isso sozinho já serve pra pegar erros de compilação cedo.

#### Instalar sem pagar o Developer Program (recomendado, grátis)

Todo push já gera um `.ipa` **não assinado** como artifact do job `build-ios`
(`MotoBridge-unsigned-ipa`, baixável em Actions → clique na execução → seção
Artifacts). Pra instalar esse `.ipa` no iPhone sem pagar nada, use um Apple ID grátis
(o mesmo que você já usa no iPhone serve) com uma ferramenta de sideload que roda no
Windows:

1. **Baixar o `.ipa`**: GitHub → aba Actions → última execução do workflow "MotoBridge
   CI" (ou dispare uma manual) → job `build-ios` → seção Artifacts, no fim da página →
   baixar `MotoBridge-unsigned-ipa` (vem como `.zip`, dentro tem o `.ipa`).
2. **Instalar o Sideloadly** (Windows/Mac, grátis): https://sideloadly.io — baixa,
   instala, abre.
3. **Conectar o iPhone** no PC por cabo USB (a primeira vez precisa confiar no
   computador, tela do iPhone pede isso).
4. **No Sideloadly**: arrastar o `.ipa` baixado pra janela do programa, selecionar o
   iPhone conectado, digitar seu Apple ID e senha (o Sideloadly usa isso só pra pedir
   um certificado de desenvolvedor grátis da Apple — não precisa de conta paga) e
   clicar em Start. Ele assina o app na hora com esse certificado grátis e instala.
5. **No iPhone**: na primeira abertura, vai pedir pra confiar no desenvolvedor — Ajustes
   → Geral → VPN e Gerenciamento de Dispositivo → confiar no seu Apple ID.
6. **Limitação a saber**: apps instalados assim com Apple ID grátis **expiram em 7
   dias** — depois disso o app para de abrir e precisa repetir o passo 4 (o Sideloadly
   lembra as configurações, é rápido). Alternativa pra não precisar repetir manualmente:
   o **AltStore** (https://altstore.io) faz a mesma coisa mas com um app "AltServer"
   que fica rodando no PC e renova o app sozinho, em segundo plano, sempre que o
   iPhone estiver na mesma rede Wi-Fi do PC por alguns minutos a cada semana.

Esse caminho não usa `fastlane`, `match` nem nenhum secret do GitHub — só o job
`build-ios`, que já está funcionando.

#### Alternativa paga: TestFlight (sem o limite de 7 dias, mas custa US$99/ano)

Se um dia quiser deixar de repetir o sideload a cada semana, o caminho é o Apple
Developer Program pago. Job `deploy-testflight`, disparado manual em Actions → Run
workflow, com conta Apple Developer paga já ativa — faltam estes passos (todos feitos
no navegador, sem precisar de Mac):

1. **Registrar o bundle ID** `com.jcbarros.motobridge` em
   https://developer.apple.com/account → Certificates, IDs & Profiles → Identifiers.
2. **Criar o app no App Store Connect** (https://appstoreconnect.apple.com → Apps → +)
   com esse mesmo bundle ID — precisa existir aí antes do primeiro upload do TestFlight.
3. **Gerar uma API Key do App Store Connect**: App Store Connect → Users and Access →
   Integrations → App Store Connect API → gerar chave com acesso "App Manager", baixar
   o `.p8` (só é permitido baixar uma vez) e anotar o Key ID e o Issuer ID.
4. **Criar um repositório git privado só pra guardar os certificados** do `match`
   (pode ser bem pequeno/vazio, ex. `MotoBridge-certs`) — o `match` versiona os
   certificados/provisioning profiles criptografados lá dentro.
5. **Configurar os secrets do repositório** (Settings → Secrets and variables →
   Actions, no repo `MotoBridge`):
   - `APPLE_TEAM_ID` — Team ID, aparece em developer.apple.com/account (canto superior).
   - `ASC_KEY_ID` e `ASC_ISSUER_ID` — do passo 3.
   - `APP_STORE_CONNECT_API_KEY` — conteúdo do `.p8` do passo 3, em base64
     (`base64 -i AuthKey_XXXX.p8 | pbcopy` no Mac, ou qualquer ferramenta de base64).
   - `MATCH_PASSWORD` — uma senha nova, só sua, pra criptografar os certificados no
     repo do passo 4 (guarde num gerenciador de senhas).
   - `MATCH_GIT_URL` — URL do repo do passo 4 (ex.
     `https://github.com/julioc-barros/MotoBridge-certs.git`).
   - `MATCH_GIT_BASIC_AUTHORIZATION` — um Personal Access Token do GitHub (classic,
     escopo `repo`) em base64 (`echo -n "usuario:token" | base64`), pra o CI conseguir
     escrever no repo de certificados.
6. **Primeira execução com `readonly: false`**: como ainda não existe nenhum certificado,
   troque temporariamente `readonly: true` por `readonly: false` no `match(...)` do
   `fastlane/Fastfile`, rode o workflow manual uma vez (isso faz o `match` criar o
   certificado de distribuição e o provisioning profile "App Store" e salvá-los no repo
   do passo 4), depois volte pra `readonly: true` e comite de novo — as próximas
   execuções só reaproveitam o certificado já criado.
7. **Disparar o workflow**: GitHub → aba Actions → "MotoBridge CI" → Run workflow. O job
   `deploy-testflight` builda, assina e sobe automaticamente pro TestFlight.
8. **No iPhone**: instalar o app TestFlight (App Store), aceitar o convite que chega no
   e-mail associado à conta Apple Developer (ou se adicionar como tester interno em App
   Store Connect → TestFlight), e instalar o build por lá. Builds do TestFlight ficam
   válidos por 90 dias e são renovados a cada novo upload — nada do limite de 7 dias do
   Apple ID grátis.

O `fastlane/Fastfile` já está pronto com esse fluxo (`match` tipo `appstore` +
`build_app` + `upload_to_testflight`); só falta essas credenciais.

### 2. Mac emprestado ou alugado por hora

Se quiser abrir o projeto no Xcode com interface gráfica em algum momento (pra debugar
visualmente, testar no simulador, etc.), sem CI: pedir emprestado um Mac de alguém por
algumas horas basta — não precisa ser seu. Serviços como MacinCloud ou AWS EC2 Mac
instances alugam acesso remoto a um Mac por hora/mês, útil só se quiser essa opção sem
pedir emprestado.

### 3. Conta Apple Developer — grátis vs. paga

Pra instalar o `.ipa` no seu iPhone (fora da App Store), duas opções:

- **Apple ID grátis**: dá pra assinar o app e instalar via ferramentas como AltStore ou
  Sideloadly, mas o app expira e precisa ser reinstalado a cada **7 dias**. Serve pra
  testar, incômodo pra uso diário.
- **Apple Developer Program (US$99/ano)**: assinatura válida por 1 ano, dá pra instalar
  via TestFlight (mais estável, sem precisar reconectar no cabo a cada semana) ou
  ad-hoc/enterprise. É o caminho recomendado se o app vai ficar de uso contínuo na moto.

## Próximos passos técnicos (não bloqueiam o MVP, mas valem registrar)

- Capturar uma sessão real com navegação ativa (cmd 20) e telemetria ativa (cmd 50) pra
  validar/corrigir `NavigationMana
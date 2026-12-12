# MotoBridge — app de navegação e telemetria para painel BLE de moto (engenharia reversa do protocolo ECP)

**MotoBridge** é um app de iPhone que conversa, via Bluetooth Low Energy (BLE), com o
painel multimídia BLE de uma **Shineray Urban 150** e manda navegação turn-by-turn
(MapKit) e telemetria para a tela da moto — sem depender do app oficial do fabricante.
Para isso, foi necessário fazer a **engenharia reversa de um protocolo binário
proprietário** (chamado aqui de **"ECP"**) a partir da captura real do tráfego BLE/WiFi
entre o painel e o celular. Framing, comandos e frames de exemplo validados byte a byte
estão documentados nos comentários de `Sources/MotoBridgeProtocol/` e nos testes de
regressão em `Tests/MotoBridgeProtocolTests/`.

> **Nota sobre o material de origem.** Esta pasta é a única parte do projeto pensada
> para ser um repositório público. O material bruto da engenharia reversa (relatório
> detalhado campo a campo, fontes decompiladas do app oficial, logs de captura BLE/WiFi)
> fica fora dela de propósito — não é publicado aqui.

## Sumário

- [Como o protocolo ECP foi descoberto](#como-o-protocolo-ecp-foi-descoberto)
- [Estrutura do repositório](#estrutura-do-repositório)
- [O que já funciona vs. o que ainda é hipótese](#o-que-já-funciona-vs-o-que-ainda-é-hipótese)
- [Como instalar e usar](#como-instalar-e-usar)
- [Limitações conhecidas](#limitações-conhecidas)
- [Pontos de melhoria / roadmap](#pontos-de-melhoria--roadmap)
- [Sobre o autor](#sobre-o-autor)
- [Licença](#licença)

## Como o protocolo ECP foi descoberto?

O painel BLE da Urban 150 não documenta nenhuma API pública — só existe o app oficial
do fabricante, que fala com ele por um protocolo binário proprietário próprio. O caminho
para entender esse protocolo foi puramente observacional, sem nenhuma documentação:

1. **Captura de tráfego real.** Com o app oficial conectado normalmente ao painel, o
   tráfego BLE foi capturado em um `btsnoop_hci.log` (log nativo de HCI/Bluetooth do
   Android) e o tráfego WiFi do modo de espelhamento de tela em um `.pcap` (via
   PCAPdroid). Esses dois logs são a fonte de verdade de todo o projeto — tudo que está
   documentado nos comentários do código é inferido a partir de bytes reais que
   trafegaram entre o painel e o celular, nunca de suposição.
2. **Decompilação do app oficial.** Para confirmar (ou refutar) as hipóteses levantadas
   só a partir dos bytes capturados, o APK do app oficial foi decompilado e as classes
   relevantes (framing de pacote, builders de comando, handshake) foram lidas e
   comparadas campo a campo com o que a captura mostrava.
3. **Validação byte a byte.** Cada frame de exemplo usado como vetor de teste em
   `Tests/MotoBridgeProtocolTests/` é um frame *realmente* capturado, não inventado — os
   testes de regressão existem para garantir que qualquer mudança futura no framing/
   checksum continue reproduzindo esses bytes exatos.
4. **Separação do que é confirmado do que é hipótese.** Nem todo campo observado teve
   seu significado confirmado contra o painel real (alguns comandos só foram vistos uma
   vez, ou nunca foram exercitados em campo). O código marca explicitamente, em cada
   comentário, o que foi *validado byte a byte* contra tráfego real e o que é *inferência
   não confirmada* — ver a tabela da próxima seção.

O resultado é o protocolo "ECP": um framing simples (marcador de início `$`, comando,
tamanho, payload, checksum XOR, marcador de fim `\n`) com uma dúzia de comandos conhecidos
(navegação, telemetria, clima, handshake, ponte WiFi para espelhamento de tela etc.).

## Estrutura do repositório

```
MotoBridge/
├── Package.swift                      # pacote Swift puro (compila em Linux/macOS, sem CoreBluetooth)
├── Sources/MotoBridgeProtocol/        # framing ECP, comandos, handshake, navegação, telemetria
│   ├── ECPFrame.swift                 # framing + checksum (byte a byte, validado)
│   ├── ECPCommand.swift               # tabela de comandos conhecidos (P2C/C2P)
│   ├── ECPHandshake.swift             # handshake de conexão + ponte WiFi
│   ├── ECPNavigation.swift            # turn-by-turn (cmd 20)
│   ├── ECPTelemetry.swift             # telemetria do veículo (cmd 50)
│   ├── ECPMirrorBridge.swift          # handshake do espelhamento de tela (porta 10930)
│   └── ECPExtras.swift                # clima, GPS, altitude, mensagem genérica
├── Tests/MotoBridgeProtocolTests/     # testes de regressão com frames reais capturados
├── iOSApp/                            # camada CoreBluetooth/MapKit/SwiftUI (só compila com Xcode/iOS)
│   ├── BLEManager.swift               # conexão BLE, handshake, envio/recebimento de frames
│   ├── NavigationManager.swift        # MapKit -> COMMAND_NAVIGATE
│   ├── TelemetryStore.swift           # COMMAND_VAN_REALTIME -> dados pra UI
│   ├── MirrorVideoPipeline.swift      # espelhamento de tela (modo painel independente)
│   ├── ContentView.swift              # UI (conexão / navegação / telemetria)
│   └── MotoBridgeApp.swift            # entry point
├── project.yml                        # gera o .xcodeproj via XcodeGen (não precisa abrir o Xcode à mão)
├── .github/workflows/build.yml        # CI: testa o protocolo + compila o app iOS na nuvem
└── fastlane/Fastfile                  # esqueleto pra gerar um .ipa assinado via CI (TestFlight)
```

## O que já funciona vs. o que ainda é hipótese?

| Parte | Status |
|---|---|
| Framing/checksum ECP, handshake (cmd 48/80) | Validado byte a byte contra captura real |
| Ponte WiFi do modo mirror (cmd 82/83) | Validado contra captura real |
| `BLEManager` (scan/connect/handshake/send/receive) | Implementado, segue o fluxo validado |
| `NavigationManager` (MapKit → cmd 20) | Implementado, mas o layout do payload do cmd 20 e o significado de `crossCode` **nunca foram confirmados** contra tráfego real — provável que os ícones no painel saiam errados até calibrar |
| `TelemetryStore` (cmd 50) | Implementado com parser "ingênuo" (1 byte por campo) — **layout real não confirmado**, valores exibidos são só pra depuração |

## Como instalar e usar?

O app conecta por BLE ao painel, abre o modo de navegação (que calcula a rota com
MapKit e manda os comandos turn-by-turn pro painel) e, opcionalmente, espelha a tela do
iPhone para o painel por WiFi.

### Pré-requisitos

- Um painel BLE compatível com o protocolo ECP aqui documentado (anuncia o UUID de
  serviço `6967` e um nome local começando em `WSB_EC_`).
- Um iPhone com iOS 16 ou mais recente.
- Um dos três caminhos de build abaixo, já que compilar um app iOS exige Xcode (que só
  roda em macOS) — isso é uma exigência da Apple, não algo que dá pra contornar. Mas não
  significa que você precisa comprar um Mac.

### Build sem Mac próprio

#### 1. CI na nuvem (já configurado neste projeto, recomendado)

O `.github/workflows/build.yml` já compila o app inteiro num runner macOS hospedado pelo
GitHub, de graça (dentro da cota gratuita de Actions). Basta ter esta pasta num
repositório no GitHub — a cada push, o job `build-ios` já confirma que o app compila,
sem tocar em nenhum Mac.

**Instalar sem pagar o Apple Developer Program (grátis):**

Todo push gera um `.ipa` **não assinado** como artifact do job `build-ios`
(`MotoBridge-unsigned-ipa`, baixável em Actions → a execução → seção Artifacts). Pra
instalar esse `.ipa` no iPhone sem pagar nada, use um Apple ID grátis (o mesmo que você
já usa no iPhone serve) com uma ferramenta de sideload que roda no Windows ou Mac:

1. **Baixar o `.ipa`**: GitHub → aba Actions → última execução do workflow "MotoBridge
   CI" (ou dispare uma manual) → job `build-ios` → seção Artifacts → baixar
   `MotoBridge-unsigned-ipa` (vem como `.zip`, dentro tem o `.ipa`).
2. **Instalar o Sideloadly** (Windows/Mac, grátis): https://sideloadly.io
3. **Conectar o iPhone** no PC por cabo USB (a primeira vez pede pra confiar no
   computador, direto na tela do iPhone).
4. **No Sideloadly**: arraste o `.ipa` baixado pra janela do programa, selecione o
   iPhone conectado, digite seu Apple ID e senha (usado só pra emitir um certificado de
   desenvolvedor grátis da Apple — não precisa de conta paga) e clique em Start.
5. **No iPhone**: na primeira abertura, confie no desenvolvedor em Ajustes → Geral → VPN
   e Gerenciamento de Dispositivo.
6. **Limitação a saber**: apps instalados assim com Apple ID grátis **expiram em 7
   dias** — depois disso o app para de abrir e o passo 4 precisa ser repetido. O
   **AltStore** (https://altstore.io) automatiza essa renovação em segundo plano.

**Alternativa paga: TestFlight** (sem o limite de 7 dias, Apple Developer Program,
US$99/ano) — o job `deploy-testflight` e o `fastlane/Fastfile` já estão prontos; faltam
só os secrets do repositório do GitHub (`APPLE_TEAM_ID`, `ASC_KEY_ID`, `ASC_ISSUER_ID`,
`APP_STORE_CONNECT_API_KEY`, `MATCH_PASSWORD`, `MATCH_GIT_URL`,
`MATCH_GIT_BASIC_AUTHORIZATION`) configurados em Settings → Secrets and variables →
Actions, com uma conta Apple Developer paga ativa.

#### 2. Mac emprestado ou alugado por hora

Para abrir o projeto no Xcode com interface gráfica (debugar visualmente, testar no
simulador), sem CI: um Mac de alguém por algumas horas já basta, ou serviços como
MacinCloud/AWS EC2 Mac instances alugam acesso remoto por hora/mês.

#### 3. Conta Apple Developer — grátis vs. paga

- **Apple ID grátis**: assina e instala via AltStore/Sideloadly, mas expira a cada 7 dias.
- **Apple Developer Program (US$99/ano)**: TestFlight (builds válidos por 90 dias,
  renovados a cada upload) ou distribuição ad-hoc/enterprise — recomendado para uso
  contínuo.

### Usando o app

1. Abra o app com o painel ligado e próximo (BLE); toque em "Conectar ao painel".
2. Depois de conectado (handshake concluído), use a aba de navegação para buscar um
   destino — o app calcula a rota com MapKit e começa a mandar turn-by-turn pro painel.
3. Para o espelhamento de tela: escolha entre "Hotspot Pessoal" (o iPhone cria a rede e
   o painel entra nela) ou "Rede da moto" (o painel oferece a própria rede e o iPhone
   entra nela) — a aba de Ajustes explica o passo a passo de cada modo.
4. A aba Debug exporta um log completo da sessão (frames BLE enviados/recebidos, estado
   da conexão, erros de rede) — útil para reportar um problema ou para quem quiser
   continuar a engenharia reversa a partir de uma captura de campo real.

## Limitações conhecidas

Como o dispositivo escolhido é o iPhone pessoal do desenvolvedor, e não um Android
dedicado, duas coisas que talvez pareçam simples não são possíveis do jeito que se
imaginaria:

1. **Ler dados do Google Maps/Waze enquanto eles navegam** (para espelhar a rota deles
   no painel) não é possível no iOS. No Android isso seria viável via
   `AccessibilityService` (o mesmo mecanismo que apps de espelhamento de notificação
   usam para ler a tela de outros apps), mas o iOS não tem equivalente — nenhum app
   terceiro consegue ler o conteúdo de outro app rodando. A alternativa real é o próprio
   app calcular a rota (MapKit, que é o que `NavigationManager` já faz) ou, no futuro,
   usar a *API* do Google Maps/Waze para pedir uma rota (não para ler a tela deles) como
   fonte alternativa dentro do próprio app.
2. **CarPlay de verdade** (aparecer como app oficial na tela do carro/moto) exige um
   entitlement especial da Apple concedido só a apps que integram com hardware CarPlay
   certificado — não dá para habilitar por conta própria para um painel DIY. Por isso o
   app conversa com o painel via BLE direto, como o app original do fabricante do painel
   faz, e não via CarPlay.

Outras limitações práticas, relacionadas ao uso de um iPhone pessoal sem entitlements de
produção:

- Partes do protocolo (telemetria, navegação) ainda não foram validadas byte a byte
  contra o painel real — ver a tabela de status acima.
- Instalação fora da App Store (sideload) expira periodicamente, a menos que se pague o
  Apple Developer Program.
- O espelhamento de tela depende de o iPhone e o painel estarem na mesma rede WiFi local
  — sair do alcance de qualquer um dos dois modos de ponte interrompe a imagem.

## Pontos de melhoria / roadmap

- Capturar uma sessão real com navegação ativa (cmd 20) e telemetria ativa (cmd 50) para
  validar/corrigir `NavigationManager` e `TelemetryStore` contra o painel de verdade —
  hoje os dois são a parte menos confirmada do protocolo.
- Confirmar a semântica do comando `deviceAuthAnnounce` (cmd 89), observado na captura
  mas nunca respondido pelo app atual.
- Suporte a outros paineis/chips do mesmo fabricante que falem o mesmo protocolo ECP
  (hoje o scan está calibrado especificamente para o padrão de nome/UUID observado na
  Urban 150).
- Explorar o uso da API oficial do Google Maps/Waze como fonte alternativa de rota,
  dentro das limitações do iOS descritas acima.
- Portar a camada `MotoBridgeProtocol` (que já é Swift puro, sem dependência de
  CoreBluetooth) para outros alvos, como um companion app Android.

## Sobre o autor

**Julio** — desenvolvedor e pesquisador de engenharia reversa de protocolos e sistemas.
Contato: [juliocbarros339@gmail.com](mailto:juliocbarros339@gmail.com) · GitHub:
[github.com/julioc-barros](https://github.com/julioc-barros)

Julio também mantém outros projetos de engenharia reversa, como o **MouseHub**. Se você
trabalha com hardware proprietário sem documentação pública e quer entender como ele
conversa com o mundo, sinta-se à vontade para abrir uma issue ou entrar em contato.

## Licença

Este projeto é distribuído sob a [licença MIT](LICENSE) — uso, cópia, modificação e
redistribuição livres, com aviso de copyright preservado e sem garantias. Sugestões de
licenciamento diferente (por exemplo, MIT + Commons Clause, restringindo revenda
comercial direta) são bem-vindas via issue.

// TelemetryStore removido na entrada 31 (junto com a aba Telemetria da UI).
//
// Motivo: 27 testes de campo — incluindo o experimento do cmd 49 (VAN_CMD/handshake de
// telemetria, entrada 30) — provaram que o painel da Urban 150 jamais ENVIA telemetria
// pelo BLE. O fluxo VAN real é o inverso (celular→painel), e este painel nem isso usa.
// O parser especulativo segue em Sources/MotoBridgeProtocol/ECPTelemetry.swift caso um
// firmware futuro mude esse comportamento. Detalhe completo no ESTADO_DO_PROJETO.md.
//
// Arquivo mantido como stub vazio (em vez de deletado) porque o project.yml inclui
// iOSApp/ por glob — um stub garante que nenhuma referência pendente a arquivo
// desaparecido quebre a geração do projeto no CI.

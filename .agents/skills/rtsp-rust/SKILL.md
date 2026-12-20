---
name: rtsp-rust
description: Projetar ou revisar o núcleo Rust, ciclo de vida de recursos e fronteira Dart FFI.
---

1. Isole política determinística de I/O, relógio e aleatoriedade. Use novos tipos para sessão, geração e tempo. Modele falhas com Result e enums estáveis.
2. Proíba unsafe no núcleo. Na ponte, restrinja-o aos pontos auditados. Registre externamente proprietário, alinhamento, tamanho, validade e liberação de cada acesso. Bloqueie integração sem revisão independente.
3. Fixe versão, larguras, unidades e limites da ABI. Rejeite versões desconhecidas antes de criar estado. Evite referências emprestadas após retorno, panics cruzando a ABI e mistura de alocadores.
4. Teste mensagens inválidas, limites, ponte ausente, dupla liberação lógica, eventos tardios, overflow e paridade com o legado. Execute fmt, clippy e testes com dependências travadas. Meça o custo da ponte separadamente.

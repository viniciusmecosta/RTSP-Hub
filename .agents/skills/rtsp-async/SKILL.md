---
name: rtsp-async
description: Controlar filas, reconexões, prazos, saturação e cancelamento de vídeo.
---

1. Separe a intenção do usuário, a geração do player e a operação em voo. Defina um único autor de cada transição, com relógio monotônico injetável.
2. Limite admissões, fila, memória e frequência de amostras. Consolide atualizações substituíveis. Reserve capacidade para encerrar e cancelar. Nenhuma trava atravessa await.
3. Prefira transições puras e um alarme para o próximo prazo. Se houver I/O assíncrono nativo, use runtime compartilhado, canais limitados, cancelamento estruturado, tarefas rastreadas e bloqueio fora do executor.
4. Um timeout não garante que o backend parou. Invalide a geração, observe a conclusão tardia, libere uma vez e impeça reutilização prematura. Teste com tempo virtual, falha parcial e fechamento sob carga.

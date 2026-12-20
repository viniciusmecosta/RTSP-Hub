---
name: rtsp-swarm
description: Coordenar tarefas independentes do RTSP Hub com baixo custo e revisão por risco.
---

1. Verifique o SHA, dependências concluídas e escopo exclusivo de escrita no estado externo. Escolha o menor modelo disponível capaz de executar a tarefa. Reserve o mais forte para decisões, ABI, concorrência, GPU e revisão crítica.
2. Distribua só o objetivo, arquivos necessários, contrato, teste e entrega. Até três executores com caminhos disjuntos. Se houver um único checkout, use um escritor por vez e revisores somente leitura. Não permita novas delegações pelos executores.
3. Pare a repetição após duas tentativas sem avanço. Envie o menor caso reproduzível ao coordenador. Divergências se resolvem pelo contrato, teste ou medição.
4. Peça a outro contexto que procure uma falha concreta em cada mudança crítica. Revise o diff integrado e rode os testes conjuntos. Salve fora do Git o ID da tarefa, base, SHA final, evidências e próxima ação.
5. Na retomada, confira ancestralidade e alterações nos arquivos de entrada. Revalide dependências afetadas. Não considere executado um teste indisponível.

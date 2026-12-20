# RTSP Hub · Regras de trabalho

Codex e demais agentes usam este arquivo como fonte comum. Priorize as instruções explícitas do usuário. Se disponível, leia ~/.codex/RTK.md e prefira rtk para comandos compatíveis, preservando saída necessária e código de retorno.

## Escopo e Git

- Trabalhe em perf/rust-video-engine ou em tarefa isolada a partir do SHA entregue pelo coordenador. Confira branch, HEAD e status. Preserve edições alheias. Nunca implemente na main.
- Sem comentários novos no código, inclusive testes. Preserve licenças e comentários existentes. Expresse invariantes com tipos, nomes e testes. Registre justificativas de unsafe e evidências fora do Git.
- Mantenha planos, relatórios, logs, vídeos, estado do swarm e documentação fora do repositório. Somente instruções de agentes e skills de projeto são exceções para texto operacional. Não adicione segredos, binários ou caches.
- Uma mudança reversível e compilável por commit, com testes relacionados. Conventional Commits em português, como `perf(video): limita a textura ao tamanho da célula`. Separe refatoração, alteração funcional e automação quando independentes. Sem commits genéricos ou formatação em massa.
- Revise o diff, adicione só caminhos próprios, execute `git diff --cached --check` e inspecione o conteúdo preparado. Em checkout compartilhado só o coordenador faz staging e commit. Sem push, PR, merge na main, tag ou release sem solicitação.

## Contratos

- Flutter mantém UI, acessibilidade, navegação por controle remoto e cofre. Preserve perfis, modo simples/avançado, HD/SD manual, foco, ciclo de vida, sondas e prévias. Mantenha as plataformas existentes.
- Um dono por sessão e por recurso nativo. Descarte eventos obsoletos por geração. Limite filas e trabalho concorrente. Não mova frames contínuos por Dart ou FFI. Separe decodificação de renderização nas métricas.
- Não exponha URLs, senhas, IPs, nomes de câmera, imagens ou dados de usuários em testes reais, telemetria ou respostas. Use dados sintéticos, IDs efêmeros e erros tipados.
- Preserve o caminho estável de reprodução até comprovar paridade, desempenho e reversão em cada plataforma. Não apresente metas como resultados.

## Seleção de skills

Leia apenas a skill de projeto da tarefa em `.agents/skills/<nome>/SKILL.md`. Se disponíveis e necessários, consulte os complementos homônimos de origem em ~/.agents/skills.

| Tarefa | Projeto | Complemento |
|---|---|---|
| Coordenação e revisão | rtsp-swarm | multi-agent-patterns |
| Rust, memória e ABI | rtsp-rust | rust-pro |
| Temporização e concorrência | rtsp-async | rust-async-patterns |
| Flutter e texturas | rtsp-flutter | flutter-expert |
| Integração, pacotes e qualidade | rtsp-validation | senior-fullstack |

Execute os testes focados antes da entrega. Informe comandos, resultados, limitações e riscos restantes. O coordenador valida o conjunto integrado. Para a migração, o plano externo padrão fica em `../RTSP-Hub-plano-rust/INICIO.md` relativo ao checkout principal. Em outra máquina use o diretório do plano fornecido na tarefa.

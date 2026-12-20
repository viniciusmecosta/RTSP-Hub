---
name: rtsp-validation
description: Validar integração Flutter e Rust, empacotamento, desempenho e reversão.
---

1. Confira pubspec, lockfiles, override local e .github/workflows/release.yml. Preserve identificadores, formatos de perfis, cofre e artefatos distribuídos.
2. Execute flutter analyze --fatal-infos --fatal-warnings em checkout limpo, flutter test e python3 -m unittest discover -s tool/tests. Para rust/Cargo.toml use cargo fmt --all -- --check, cargo clippy --workspace --all-targets --locked -- -D warnings e cargo test --workspace --locked a partir de rust/.
3. Inspecione as bibliotecas por arquitetura no artefato final, abra o app instalado e reproduza um fluxo de teste. Teste pacote incompatível e retorno ao caminho anterior sem perder configurações.
4. Compare a mesma máquina, codec, resolução, FPS, perfil, grade e versão do player em release. Registre custos, fluidez, falhas e lacunas fora do repositório. Bloqueie ativação por plataforma sem evidência.

---
name: rtsp-flutter
description: Alterar monitor Flutter, sessões, prévias e superfícies de vídeo multiplataforma.
---

1. Preserve a injeção de sessões para testes, ValueNotifier, material_ui, identidade das superfícies, semântica, teclado, toque, D-pad e Voltar.
2. Informe dimensões físicas só quando mudarem. Valide que a geração, controller, widget e primeiro quadro continuam válidos após operações assíncronas. Evite reconstruções por frame e callbacks duplicados.
3. Separe resolução de entrada, textura, FPS nominal e apresentação observada. Preserve escolha manual, subfluxos e retorno da ampliação.
4. Cubra monitor_focus, monitor_camera_tile, remote_navigation e testes de política afetados. Verifique em dispositivo real reconexão, troca rápida, mudança de DPI, pausa e retomada. Profile UI e raster em separado.

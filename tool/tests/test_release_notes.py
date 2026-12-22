import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from release_notes import parse_commit, render_release_notes


class ReleaseNotesTest(unittest.TestCase):
    def test_parses_conventional_commits_and_ignores_noise(self):
        self.assertEqual(parse_commit('feat(monitor): abre camera direto'), ('feat', 'abre camera direto', False))
        self.assertEqual(parse_commit('fix!: corrige foco'), ('fix', 'corrige foco', True))
        self.assertEqual(parse_commit('chore: atualiza versao para 0.1.0'), ('maintenance', 'atualiza versao para 0.1.0', False))
        self.assertEqual(parse_commit('mensagem livre'), ('other', 'mensagem livre', False))

    def test_groups_commits_and_lists_installers(self):
        notes = render_release_notes(
            'v0.1.0',
            [
                'feat: modo tela inicial',
                'fix: foco no controle',
                'perf: indicador leve',
                'Merge branch main',
                'chore: atualiza versao para 0.1.0',
                'docs: guia android tv',
                'feat!: remove legado',
            ],
            '0.1.0',
        )
        self.assertIn('### Novidades\n- modo tela inicial\n- remove legado (quebrante)', notes)
        self.assertIn('### Correções\n- foco no controle', notes)
        self.assertIn('### Desempenho\n- indicador leve', notes)
        self.assertIn('### Manutenção\n- guia android tv', notes)
        self.assertNotIn('atualiza versao', notes)
        self.assertNotIn('Merge branch', notes)
        self.assertIn('RTSP-Hub-0.1.0-android-armeabi-v7a.apk', notes)
        self.assertIn('rtsp-hub_0.1.0_amd64.deb', notes)
        self.assertIn('RTSP-Hub-0.1.0-linux-x64.tar.xz', notes)
        self.assertIn('desinstale antes de instalar', notes)
        self.assertIn('RTSP-Hub-Setup-0.1.0-x64.exe', notes)
        self.assertIn('RTSP-Hub-0.1.0-windows-x64-portable.zip', notes)
        self.assertIn('SHA256SUMS', notes)

    def test_empty_history_still_produces_installer_section(self):
        notes = render_release_notes('v0.1.0', ['Merge branch main'], '0.1.0')
        self.assertIn('Sem alterações registradas.', notes)
        self.assertIn('## Instaladores', notes)


if __name__ == '__main__':
    unittest.main()

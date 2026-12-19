"""在 workspace 之外验证单一 Git 依赖和五端 Flutter 插件选择。"""

import argparse
import json
from pathlib import Path
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--url', default=Path(__file__).resolve().parents[1].as_uri())
    parser.add_argument('--ref', default='HEAD')
    args = parser.parse_args()
    implementations = {
        'android': 'stream_audio_android',
        'ios': 'stream_audio_darwin',
        'macos': 'stream_audio_darwin',
        'windows': 'stream_audio_windows',
        'linux': 'stream_audio_linux',
    }

    with tempfile.TemporaryDirectory() as directory:
        app = Path(directory) / 'consumer_check'
        subprocess.run([
            'flutter', 'create', '--empty', '--no-pub',
            '--platforms=' + ','.join(implementations), str(app),
        ], check=True)
        # 本仓库 example 共享工作区，不能发现子包意外回退到 hosted 源的问题。
        (app / 'pubspec.yaml').write_text(f"""name: consumer_check
publish_to: none
environment:
  sdk: ^3.13.0
dependencies:
  flutter:
    sdk: flutter
  stream_audio:
    git:
      url: {json.dumps(args.url)}
      ref: {json.dumps(args.ref)}
      path: packages/stream_audio
""", encoding='utf-8')
        subprocess.run(['flutter', 'pub', 'get'], cwd=app, check=True)
        config = json.loads((app / '.dart_tool/package_config.json').read_text(encoding='utf-8'))
        roots = {p['name']: p['rootUri'].rstrip('/') for p in config['packages']}
        packages = roots['stream_audio'].rsplit('/', 1)[0]
        for name in {*implementations.values(), 'stream_audio_platform_interface', 'stream_audio_desktop'}:
            if roots.get(name) != f'{packages}/{name}':
                raise SystemExit(f'{name} 未与主包解析到同一次 Git 检出')
        plugins = json.loads((app / '.flutter-plugins-dependencies').read_text(encoding='utf-8'))['plugins']
        for platform, name in implementations.items():
            if name not in {p['name'] for p in plugins[platform]}:
                raise SystemExit(f'{platform} 缺少 {name}')
            print(f'{platform} -> {name}')


if __name__ == '__main__':
    main()

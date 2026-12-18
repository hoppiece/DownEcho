# <img src="docs/images/icon.png" width="44" alt=""> DownEcho

[English](README.md) · [音声処理の仕組み](docs/architecture.ja.md) · [開発とテスト](CONTRIBUTING.md)

DownEcho は Apple Silicon 搭載の Mac で、マイク入力、Mac の再生音、音声ファイルを文字に起こします。音声認識と話者分離は Mac 内で処理します。画面表示は日本語と英語に対応しています。

![架空の会話を使った動作例。途中結果が話者ごとに確定し、録音を聞き返すと該当箇所が青くなります。](docs/images/demo-ja.gif)

## ビルド

macOS 15 以降と、Swift 6 を含む Xcode または Command Line Tools が必要です。リポジトリのルートで実行します。

```sh
./build.sh
open .build/DownEcho.app
```

初回に推論ライブラリと約 2.4 GiB のモデルをダウンロードし、[SHA-256](Dependencies.lock) を照合します。ビルド後はオフラインで使えます。

## 使い方

- **文字起こし**　入力元を選び、「開始」または ⌃⌥スペース。収録中も入力を切り替えられます。アプリを絞るときは「再生元」で選び、「完了」を押します。通話をミュートしても DownEcho のマイクは有効です。
- **音声入力**　他のアプリの入力欄で、同じ ⌘ キーを2回押して開始し、もう一度2回押して停止します。マイクだけを使い、アクセシビリティの許可を受けてクリップボード経由で貼り付けます。
- **聞き返す**　音声ファイルは ⌘O で開きます。収録した音声を残す場合は開始前に「録音を保存」をオンにします。発話の再生ボタンでその箇所を聞き返せます。話者名はクリックして変更できます。
- **保存する**　終了前に本文を TXT または SRT で保存します。音声と SRT を一緒に開くと同期再生を復元できます。録音が複数ある場合は、それぞれ「この音声の字幕を保存」を選びます。

マイクとシステムオーディオ録音は、使う機能に応じて macOS で許可します。DownEcho は音声や認識文を外部に送信しません。機密情報を扱う際は、保存先の同期設定やクリップボード管理アプリも確認してください。

## モデルとライセンス

| 使用技術 | 用途 | ライセンス |
| --- | --- | --- |
| [Silero VAD v6.2](https://github.com/snakers4/silero-vad/tree/v6.2) | 発話検出 | MIT |
| [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0)・[論文](https://arxiv.org/abs/2612.19230) | 音声認識、2B Q8_0 | Apache-2.0 |
| [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization)・[論文](https://arxiv.org/abs/2611.12246) | 話者分離、BF16 | OpenMDW-1.1 |
| [transcribe.cpp v0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) と ggml | 推論 | MIT |

DownEcho 本体は [Apache-2.0](LICENSE) です。GGUF への変換元と同梱物のライセンスは[第三者の著作物について](Resources/Licenses/Models.txt)に記載しています。

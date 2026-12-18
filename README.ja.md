# <img src="docs/images/icon.png" width="44" alt=""> DownEcho

[English](README.md) · [アーキテクチャ](docs/architecture.ja.md) · [開発とテスト](CONTRIBUTING.md)

Apple Silicon 搭載の Mac で、マイク入力・Mac の再生音・音声ファイルをローカルで話者分離し文字起こしする macOS アプリです。

**Cohere Transcribe 2**（2B `Q8_0`）、**NVIDIA Nemotron 3 Diarization**（`BF16`）、**Silero VAD v6.2**（`F32`）を `transcribe.cpp`（`ggml`）経由で単一のネイティブアプリに統合しています。クラウド API・仮想オーディオドライバは不要です。音声と認識結果は Mac 内で処理します。

![架空の会話を使った動作例。途中結果が話者ごとに確定し、録音を聞き返すと該当箇所が青くなります。](docs/images/demo-ja.gif)

## インストール

Apple Silicon 搭載 Mac、macOS 15 以降に対応します。[GitHub Releases](https://github.com/hoppiece/DownEcho/releases/latest) から **DownEcho-macOS-arm64.zip** をダウンロードし、展開した **DownEcho.app** を「アプリケーション」に移動します。

初回に「ダウンロード」を押すと、Hugging Face から 3 モデル（計約 2.55 GB）を取得します。サイズと SHA-256 を検証し、`~/Library/Application Support/DownEcho/Models/` に保存します。以後はオフラインで使用できます。

## 主な機能

- **ローカル音声認識＋話者分離**: Cohere Transcribe 2（日本語・英語の自動判定または固定、逐語／言いよどみ低減）と Nemotron 3 Diarization（入力元・収録ごとに最大 8 話者）を組み合わせて処理します。収録中は途中結果を表示しつつ、発話確定時に話者付きの発話区間へ整理します。
- **仮想ドライバ不要の音声取得**: マイク入力（`AVAudioEngine`）に加え、Core Audio プロセスタップ（`AudioHardwareCreateProcessTap`）で Mac 全体またはアプリ単位の再生音を取得します（音声のみ取得し、画面映像・音量・出力ルーティングには干渉しません）。収録中のソース切り替えも同一タイムライン上で行えます。
- **ファイル文字起こしと同期再生**: 音声ファイル（`⌘O`）のオフライン処理に対応します。ライブ収録時に「録音を保存」を有効にすると 16 kHz モノラル WAV を保存でき、0.5×〜2× 再生・発話ループ・話者名の変更・TXT / SRT 書き出しが可能です。音声と SRT を一緒に開くと、再推論なしで同期再生を復元できます。
- **⌘ 2回押しでの音声入力**: 他のアプリの入力欄で同じ `⌘` キーを 2 回押すと、マイク音声を認識して貼り付けます（アクセシビリティ許可が必要）。元のクリップボード内容を退避・復元します。
- **日英 UI**: アプリの表示言語と音声認識の対象言語を独立して切り替えられます。

## ソースからビルド

Apple Silicon 搭載 Mac、macOS 15 以降、Swift 6 を含む Xcode または Command Line Tools が必要です。

```sh
./build.sh
open .build/DownEcho.app
```

初回ビルド時に `TranscribeCpp.xcframework`（`v0.6.0`）と約 2.4 GiB の GGUF モデルを取得し、[Dependencies.lock](Dependencies.lock) の SHA-256 を検証したうえで `DownEcho.app/Contents/Resources/Models/` に同梱します。ビルド後は完全にオフラインで動作します。

デフォルトではアドホック署名を使用します。再ビルド時に macOS の権限許可を維持したい場合は `DOWNECHO_SIGN_IDENTITY` を指定してください（詳細は [CONTRIBUTING.md](CONTRIBUTING.md)）。

## 運用上の注意

- **ショートカット**: `⌃⌥Space` でアプリ内の文字起こしを開始・停止します。左右いずれかの `⌘` 2 回押しは他アプリへのマイク音声入力専用です。
- **権限**: 機能に応じてマイク・システムオーディオ録音、および `⌘` 2 回押し音声入力用にアクセシビリティの許可が必要です。通話アプリ側でミュートしても DownEcho のマイク入力は有効のままになります。
- **ローカル保存とプライバシー**: 音声やテキストの外部送信は行いません。WAV / TXT / SRT はアトミックな書き換えと所有者のみ読み書き可能な権限（`0600`）でローカル保存され、アプリ終了時に本文を自動保存することはありません。Core Audio プロセスタップおよびアクセシビリティ音声入力の制約上 App Sandbox は無効であり、音声入力時は一時的にクリップボード（`TransientType` / `ConcealedType` 付与）を経由するため、機密情報を扱う際はクラウド同期フォルダやクリップボード管理ツールの設定も確認してください。

## モデルとライセンス

| コンポーネント | 役割 | 量子化 / 実行基盤 | ライセンス |
| --- | --- | --- | --- |
| [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0)・[論文](https://arxiv.org/abs/2612.19230) | 音声認識（2B） | `Q8_0` GGUF | Apache-2.0 |
| [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization)・[論文](https://arxiv.org/abs/2611.12246) | 話者分離（最大 8 人/系統） | `BF16` GGUF | OpenMDW-1.1 |
| [Silero VAD v6.2](https://github.com/snakers4/silero-vad/tree/v6.2) | 発話区間検出（32 ms） | `F32` GGUF | MIT |
| [transcribe.cpp v0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) / `ggml` | Metal / CPU 推論 | `CTranscribe.framework` | MIT |

DownEcho 本体のライセンスは [Apache-2.0](LICENSE) です。GGUF 変換元および同梱物のライセンスは [Resources/Licenses/Models.txt](Resources/Licenses/Models.txt)、パイプラインの内部設計は [docs/architecture.ja.md](docs/architecture.ja.md) を参照してください。

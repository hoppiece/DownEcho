# <img src="docs/images/icon.png" width="44" alt=""> DownEcho

[English](README.md) · [アーキテクチャ](docs/architecture.ja.md) · [開発とテスト](CONTRIBUTING.md)

DownEcho は Apple シリコン搭載の Mac で、マイクやアプリの音声を話者ごとに文字起こしします。日本語と英語に対応し、必要に応じて訳文を並べて表示できます。認識も翻訳も Mac 内で実行します。

![架空の会話を使った動作例。途中結果が話者ごとに確定し、録音を聞き返すと該当箇所が青くなります。](docs/images/demo-ja.gif)

## インストール

macOS 15 以降が必要です。[GitHub Releases](https://github.com/hoppiece/DownEcho/releases/latest) から **DownEcho-macOS-arm64.zip** をダウンロードし、展開した **DownEcho.app** を「アプリケーション」に移動します。配布版は Developer ID で署名し、Apple の公証を受けています。

初回起動時に **ダウンロード** を選ぶと、Hugging Face から音声用の 3 モデル（計約 2.55 GB）を取得します。以後はオフラインで使用できます。

## 使い方

- **音声認識モデル**　停止中に **設定 → 文字起こし → モデル** から選びます。音声言語も同じ欄で設定できます。既定の **Cohere 2** は日英混在に対応します。日本語専用の試験版 **Haas-ja 1.5 β** は、初回選択時に確認してから約 1.30 GB を追加で取得します。
- **会議や動画**　サイドバーで入力元を選び、**開始** または `⌃⌥スペース` で文字起こしを始めます。**設定 → 入力** でマイクの機種と再生元のアプリを選べます。通話アプリをミュートしても DownEcho のマイク入力は続きます。
- **録音と再生**　開始前に **録音を保存** をオンにすると、モノラルの WAV が残ります。音声と書き出した SRT を一緒に `⌘O` で開くと、再認識せずに字幕から該当箇所を再生できます。
- **履歴**　停止後に `⌘S` で名前を付けて保存します。左の **履歴** から開くと、話者名や発話時刻、音声との対応も戻ります。以前の WAV と SRT は一緒に `⌘O` で開き、`⌘S` で追加できます。
- **続きから録音**　履歴を開いて **続きから録音** を押します。新しい WAV を作り、同じ文書の末尾から時刻をつなぎます。追記を残すには再度 `⌘S` を押します。別の文書を始めるには `⌘N` を使います。
- **音声入力**　ほかのアプリの入力欄で、左右どちらか同じ `⌘` キーを 2 回押して開始・停止します。アクセシビリティの許可が必要です。

マイクと再生元 1 つを併用すると、スピーカー音の回り込みを自動で抑えます。**設定 → マイク** では雑音の低減も選べます。どちらも認識用のマイク音声だけに適用し、保存する WAV や通話相手に届く音声は変えません。

## リアルタイム翻訳

サイドバーの **翻訳** をオンにします。初回は [PLaMo コミュニティライセンス](https://plamo.preferredai.jp/info/plamo-community-license-ja) を確認し、同意後に 2 モデル（計約 2.38 GB）を取得します。**設定 → モデルとライセンス → PLaMo 3 Translate** からも取得できます。商用利用には条件があります。

翻訳は起動時にオフです。日英の自動切り替えに加え、翻訳先を日本語または英語に固定できます。訳文は原文の下に表示され、**設定 → 原文と訳文 → 左右** で 2 列に切り替えられます。TXT・SRT と他アプリへの音声入力には原文を使います。

## ソースからビルド

Xcode または Command Line Tools（Swift 6）が必要です。配布版と同じく、初回起動時に音声モデルを取得する構成をビルドします。

```sh
git clone https://github.com/hoppiece/DownEcho.git
cd DownEcho
./build.sh distribution
open .build/DownEcho.app
```

開発中はリポジトリで `make install` を実行すると、インストール済みの DownEcho を更新できます。既存の署名に対応する鍵が必要です。[署名とインストール先](CONTRIBUTING.md#local-builds)

音声モデルを同梱する場合は `./build.sh` を実行します。どちらも Haas と翻訳モデルは別途取得します。依存ファイルは [Dependencies.lock](Dependencies.lock) の SHA-256 で検証します。手元のビルドは既定でアドホック署名になるため、更新時に macOS の許可を求められる場合があります。[開発とテスト](CONTRIBUTING.md)

## 権限とプライバシー

入力元に応じてマイクやシステムオーディオ録音の許可を求めます。「履歴に保存」を選んだ文書だけを、この Mac に保存します。音声は元のファイルを参照します。履歴から削除しても、音声や書き出した TXT・SRT は残ります。⌘ 2 回の音声入力は履歴に残りません。他アプリへの音声入力は一時的にクリップボードを使います。機密情報を扱う場合は、クリップボード管理ツールや保存先の同期設定も確認してください。

## モデルとライセンス

| コンポーネント | 役割 | 量子化 / 実行基盤 | ライセンス |
| --- | --- | --- | --- |
| [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) · [論文](https://arxiv.org/abs/2612.19230) | 音声認識（2B） | `Q8_0` GGUF | Apache-2.0 |
| [Haas-ja-v1.5](https://huggingface.co/third-intelligence/Haas-ja-v1.5) · [Haas-ASR](https://github.com/third-intelligence/Haas-ASR/tree/main/ondevice/coreml) | 日本語の音声認識（試験版） | [FP16 Core ML](https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML) | Apache-2.0 |
| [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) · [論文](https://arxiv.org/abs/2611.12246) | 話者分離（最大 8 人/系統） | `BF16` GGUF | OpenMDW-1.1 |
| [Silero VAD v6.2](https://github.com/snakers4/silero-vad/tree/v6.2) | 発話区間検出（32 ms） | `F32` GGUF | MIT |
| [PLaMo 3 Translate 0.8B](https://huggingface.co/pfnet/plamo-3-translate-0.8b-GGUF) / [2B](https://huggingface.co/pfnet/plamo-3-translate-2b-GGUF) | 途中訳 / 確定訳 | `Q4_K_M` GGUF | [PLaMo Community License](https://plamo.preferredai.jp/info/plamo-community-license-ja) |
| [SpeexDSP 1.2.1](https://github.com/xiph/speexdsp/tree/SpeexDSP-1.2.1) · [Valin, 2007](https://arxiv.org/abs/1602.08044) | エコー・雑音抑制 | 静的リンク | [BSD](https://github.com/xiph/speexdsp/blob/SpeexDSP-1.2.1/COPYING) |
| [transcribe.cpp v0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) / `ggml` | 音声用 Metal / CPU 推論 | `CTranscribe.framework` | MIT |
| [llama.cpp b13360](https://github.com/ggml-org/llama.cpp/releases/tag/b13360) | 翻訳用 XPC サービス | `llama.framework` | MIT |

DownEcho 本体のライセンスは [Apache-2.0](LICENSE) です。GGUF 変換元および同梱物の通知は [Resources/Licenses/Models.txt](Resources/Licenses/Models.txt) と [NOTICE](NOTICE)、パイプラインの内部設計は [docs/architecture.ja.md](docs/architecture.ja.md) を参照してください。

Built with PLaMo

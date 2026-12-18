# DownEcho

DownEcho は Apple Silicon 搭載の Mac で動く日本語・英語対応の音声入力・文字起こしアプリです。マイク、Mac の再生音、選んだアプリの音声、音声ファイルを扱います。認識と話者判定は Mac 内で実行します。

- 入力欄で ⌘ を2回押して音声入力を開始し、同じ操作で停止します。
- マイクと通話アプリの音声を別々に認識できます。話者名はクリックして変更できます。
- 同じ話者の発言は画面上でまとめて表示します。編集・再生位置の強調・字幕の保存には元の区間を使います。
- 必要なときだけ録音し、発話をクリックして再生できます。音声と SRT を一緒に開くと再認識せずに字幕を復元できます。
- 日本語・英語の固定と自動言語判定に対応し、字幕を SRT、時刻付き本文を TXT で保存できます。

[English guide](docs/Guide.en.md) · [操作ガイド](docs/Guide.ja.md) · [モデル設定と制約](docs/Model-Tuning.md) · [開発とテスト](CONTRIBUTING.md)

起動時の入力は「マイク ＋ Mac」です。⌘ を2回押す音声入力はマイクのみを使います。表示言語は「設定」→「アプリの言語」、認識する言語はサイドバーの「音声言語」で選びます。

## ビルド

Apple Silicon、macOS 15 以降、Swift 6 を含む Xcode または Command Line Tools が必要です。リポジトリのルートで実行します。

```sh
./build.sh
open .build/DownEcho.app
```

初回は GitHub から推論ライブラリ、Hugging Face から合計約 2.4 GiB のモデルを取得します。取得元、バージョン、SHA-256 は [Dependencies.lock](Dependencies.lock) に固定しています。キャッシュが揃えばオフラインでビルドできます。検証に失敗した場合はキャッシュ中の該当ファイルを確認してください。ハッシュの異なるファイルは使いません。

標準ではローカル用のアドホック署名を使います。起動中のアプリを終了してから更新してください。再ビルドのたびに macOS の許可が外れることがあります。コード署名用の証明書がある場合は、ビルド時に環境変数 `DOWNECHO_SIGN_IDENTITY` にその名前またはハッシュを指定できます。同じ署名IDとアプリIDを継続して使うと、macOS が更新前後のアプリを識別しやすくなります。タイムスタンプの取得と公証は行いません。

## 最初の使用

使う機能に応じて、macOS の「プライバシーとセキュリティ」で許可します。

| 機能 | 必要な許可 |
| --- | --- |
| 音声ファイルの認識・字幕の復元 | マイク、システム音声、アクセシビリティの許可は不要 |
| マイクの認識 | マイク |
| Mac またはアプリの再生音 | システムオーディオ録音 |
| ⌘ を2回押して他のアプリに音声入力 | マイクとアクセシビリティ |

録音の保存は起動時にオフです。オンにすると、アプリを終了するかオフに戻すまで、新規文書でも録音を保存します。⌘ を2回押した音声入力は録音や会議の文書に含めず、直近の確定文をメモリに保持します。「音声」メニューでコピーまたは消去できます。音声入力は確定した文を一時的にクリップボードに置き、入力先へ貼り付けます。保存先の同期設定、入力先アプリ、クリップボード管理ツールによっては内容が外部に送られます。会議を録音する際は参加者と扱いを確認してください。

## 開発

```sh
./build.sh unit  # アプリ全体の型検査とモデル不要のテスト
./build.sh test  # macOS の合成音声と実モデルを使う統合テスト
```

第2引数でビルド用ディレクトリを変更できます。`app` の第3引数には出力先の `DownEcho.app` を指定できます。詳細は [CONTRIBUTING.md](CONTRIBUTING.md) を参照してください。

## ライセンス

DownEcho 本体は [Apache-2.0](LICENSE) です。推論ライブラリとモデルには個別のライセンスが適用されます。リポジトリにモデルの重みや推論バイナリは含まれません。ビルド時にアプリに同梱する [出典・ライセンス・変更の表示](Resources/Licenses/Models.txt) を確認してください。

| 依存関係 | 形式 | ライセンス |
| --- | --- | --- |
| [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) | 2B、Q8_0 GGUF | Apache-2.0 |
| [Silero VAD](https://github.com/snakers4/silero-vad) | v6.2、F32 GGUF | MIT |
| [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) | BF16 GGUF | OpenMDW-1.1 |
| [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) と ggml | v0.6.0 XCFramework | MIT |

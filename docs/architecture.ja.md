# DownEcho アーキテクチャ

[DownEcho](../README.ja.md) · [English](architecture.md)

本ドキュメントは DownEcho の内部設計をまとめた技術資料です。仮想オーディオドライバを使わない音声取得、マルチソースのタイムライン統合、ウィンドウ型 ASR（**Cohere Transcribe 2**）とストリーミング／オフライン話者分離（**NVIDIA Nemotron 3 Diarization**）の結合、ウィンドウ再認識による取りこぼし回復、および UI・同期再生・音声入力の実装方針を扱います。

---

## 1. システム構成とモデルスタック

DownEcho は macOS 15 以降（Apple Silicon / `arm64`）向けの Swift / AppKit / SwiftUI アプリで、`CTranscribe.framework`（`transcribe.cpp` v0.6.0 + `ggml`）を直接リンクします。3 つのモデルと推論フレームワークは `./build.sh` 実行時に [`Dependencies.lock`](../Dependencies.lock) の SHA-256 で検証され、`DownEcho.app/Contents/Resources/Models/` に同梱されます。アプリ本体には実行時のネットワーク通信コードが存在しません。

```text
  音声入力（コールバック）                  Signal キュー (local.downecho.vad)             Inference キュー (local.downecho.decode)
  ┌──────────────────────────┐           ┌──────────────────────────────────────┐      ┌────────────────────────────────────────────┐
  │ AVAudioEngine（マイク）   │──┐        │ 系統別 Resampler（16 kHz モノラル）   │      │ Nemotron 3 Diarization (BF16, 4 threads)   │
  │ CATap + 集約デバイス      │──┼─Gate──►│  ├─► Recording（4096-blk WAV 合成）  │      │  ├─ ライブ: 単調 Prefix (LOW_LATENCY)       │
  │ AVAudioFile（ファイル）   │──┘        │  ├─► ファイル生波形（オフライン）────┼─────►│  └─ ファイル: 連続入力 (VERY_HIGH_LATENCY)  │
  └──────────────────────────┘           │  └─► Silero VAD v6.2 (32 ms, CPU)    │      │                                            │
                                         │       └─► Segmenter (Phrase 送出) ───┼─────►│ Cohere Transcribe 2 (2B Q8_0, Metal/Auto)  │
                                         └──────────────────────────────────────┘      │  ├─ 打ち切り・反復時の二分割再認識          │
                                                                                       │  ├─ PhraseReview による抜け回復           │
                                              Main キュー (Studio / SwiftUI)           │  └─ 自動言語時の日本語タイミング補完        │
                                         ┌──────────────────────────────────────┐      │                                            │
                                         │ DraftRows + TranscriptIndex/Layout   │◄─────┤ SpeakerAlignment（重なり判定 + Viterbi）   │
                                         │ InputLevels / SessionStats / Replay  │      └────────────────────────────────────────────┘
                                         │ DictationHUD + PasteQueue            │
                                         └──────────────────────────────────────┘
```

| モデル | 同梱ファイル (`Resources/Models/`) | 実行バックエンド / スレッド | セッション単位 | 役割 |
| --- | --- | --- | --- | --- |
| Silero VAD v6.2 | `silero-vad-v6.2-F32.gguf` | `TRANSCRIBE_BACKEND_CPU`, `n_threads = 1` | アクティブな `Track` ごとに 1 状態 | 512 サンプル（32 ms）単位の発話確率 |
| Cohere Transcribe 2 (2B) | `cohere-transcribe-2.0-Q8_0.gguf` | `TRANSCRIBE_BACKEND_AUTO`（Apple Silicon では Metal） | 全セッションで単一の `Decoder` を共有 | ウィンドウ ASR（逐語 / 整形）、必要時のみ単語時刻 |
| NVIDIA Nemotron 3 Diarization | `Nemotron-3-Diarization-BF16.gguf` | `TRANSCRIBE_BACKEND_AUTO`, `n_threads = 4` | `Pipeline` ごとに 1 モデル、`Track` ごとに 1 ストリーム | 話者活動区間の推定（1 系統あたり最大 8 話者） |

`transcribe_init_backends_default()` はプロセス初期化時に 1 度だけ実行されます（[`Engine.swift`](../Sources/Engine.swift)）。共有 `Decoder` は起動時に非同期ウォームアップし、アプリ終了時は C++ の静的デストラクタより先に `Studio.shutdown()` から明示的に `transcribe_close` を呼んで Metal バッファを解放します。

---

## 2. 並行制御・スケジューリング・バックプレッシャ

各ステージの可変状態は単一のシリアルキューに閉じ込められています（[`Pipeline.swift`](../Sources/Pipeline.swift)、[`Studio.swift`](../Sources/Studio.swift)）。

| キュー / コンテキスト | 所有する状態 | 制約 |
| --- | --- | --- |
| Core Audio IO (`local.downecho.coreaudio`) / `AVAudioEngine` タップ | `AudioBufferList` を `ownedBuffer` で即時 `memcpy` し、`systemUptime` を付与 | リサンプリング・推論・ファイル I/O を行わない |
| `Inputs.Gate` (`NSLock`) | 有効な `[Track: UUID]` マップ | ロック内では ID 照合または `signal` キューへの境界投入のみ実行 |
| `local.downecho.vad` (`signal`, `.userInitiated`) | 系統別 `Resampler`、`Segmenter` (`Silero`)、不連続検知、RMS メータ、`Recording` WAV ライタ | リアルタイム入力に遅延しない速度で処理 |
| `local.downecho.decode` (`inference`, `.userInitiated`) | `Nemotron` ストリーム、`PhraseReview`、`Decoder.recognize`、`SpeakerAlignment`、オフライン `filePhrases` | GPU / ggml セッションへの単一アクセス経路 |
| `local.downecho.load` (`loader`, `.userInitiated`) | 共有 `Decoder` のライフサイクル、`Pipeline` の非同期構築、SRT 復元 | メインキューを同期ブロックしない |
| メインキュー | `Studio`、`Inputs` デバイス寿命、`DictationTarget` / `PasteQueue`、SwiftUI / AppKit ビュー | `Event` 単位で非同期通知を受信 |

### 優先度制御とバックプレッシャ

1. **途中結果（ドラフト）の間引き**: ライブの途中認識は `backlog` ロック下の `drafts: [Track: Phrase]` に系統あたり最新 1 件のみ保持します。`nil` から新規登録されたときだけ `inference` にタスクを積み、取り出し時に `pendingFinals > 0` なら途中結果を破棄して確定処理を優先します。さらに、Nemotron の増分更新後に `pendingFinals > 0 || drafts[track] != nil` を再確認することで、話者分離の進捗だけ維持して古い ASR をスキップします。
2. **確定キューの上限制御**: 確定発話（およびオフライン時の生音声チャンク）は `DispatchSemaphore`（ファイル時は `16`、ライブ時は `max(12, tracks.count * 3)`）で上限管理します。ファイル処理は `capacity.wait()` で無音区間も含めて読み込み速度を抑制し、ライブ処理は非ブロッキングの `capacity.wait(timeout: .now())` を使って追いつけない場合に暗黙ドロップせずエラーで停止します。
3. **発話単位の設定固定（`RecognitionPolicy`）**: 収録中の言語・整形・話者分離トグル変更は `RecognitionPolicy.resolve` が `phrase.id` 単位で固定し、同一発話の途中結果と確定結果（および Nemotron の増分プレフィックス）が同じ設定で処理されるようにします。
4. **終了順序の保証**: 異常中断や終了時（`Studio.shutdown`）は、入力停止（`inputs.stop()`）→ `Pipeline.discard()`（`signal.sync` → `inference.sync`）→ `loader.sync`（`Decoder.close()`）の順で確実にドレインします。

---

## 3. 音声取得・ライブ入力切り替え・共通時間軸の録音

### 取得バックエンド（[`Capture.swift`](../Sources/Capture.swift)）

- **マイク**: `AVAudioEngine` の入力バスに 1024 フレームのタップを設置します。デバイス選択は再接続で変わる `AudioObjectID` ではなく Core Audio UID（`kAudioOutputUnitProperty_CurrentDevice`）で保持し、`MicrophoneMonitor`（`kAudioHardwarePropertyDevices`）と `.AVAudioEngineConfigurationChange` で抜き差しや構成変更を監視します。
- **Mac 全体・アプリ別の再生音**: Core Audio プロセスタップ（`AudioHardwareCreateProcessTap` + `CATapDescription`）をプライベート集約デバイス（`kAudioAggregateDeviceIsPrivateKey = true`、`kAudioSubTapDriftCompensationKey = true`、`muteBehavior = .unmuted`）に接続します。音声専用経路のため、画面映像の取得・仮想オーディオドライバの導入・ユーザの音量や出力先の変更は一切発生しません。
- **マルチプロセスアプリの集約**: `PlaybackApp.discover()` は各 Core Audio プロセスから外側の `.app` バンドルを辿り、Chromium / Electron 系の `.helper` プロセスもパス遡及または `NSWorkspace.urlForApplication(withBundleIdentifier:)` で親アプリに統合します。ただし、単一の音声プロセスを共有するブラウザタブ同士は Core Audio の仕様上分離できません。

### 収録中の無停止ソース切り替え

`Inputs.replace` と `Pipeline.prepareSwitch` により、収録を止めずにマイク・Mac 全体・対象アプリを切り替えられます。

1. 変更のない系統はそのまま維持します。
2. 新しいデバイスを開き、新規系統の `Segmenter`（Silero VAD 状態を含む）をロック外で先に準備します。途中で失敗した場合は新規デバイスだけを閉じて元の収録を継続します。
3. `gate.swap(nextIDs, commit: commit)` のロック内では、`signal.async` による切り替え処理（削除系統のフラッシュと追加系統の登録）の投入と有効 UUID マップの差し替えのみを行います。旧デバイスから遅延到着したコールバックは `gate.deliver` が破棄するため、`[旧バッファ末尾] → [系統フラッシュ・切り替え] → [新バッファ先頭]` の順序が保証されます。
4. 削除されたデバイスはロック外で閉じます。

### 時刻管理・無音監視・WAV 合成（[`Pipeline.swift`](../Sources/Pipeline.swift), [`Recording.swift`](../Sources/Recording.swift)）

- 各系統は独立した `Resampler`（`AVAudioConverter` 高品質ダウンミックス、16 kHz モノラル Float32）を持ちます。
- `Pipeline.feed` は 16 kHz サンプルクロック（`lastEnd[track]`）上で連続時刻を管理してコールバックジッタによる微小ギャップを防ぎ、`> 0.45 秒` の不連続を検知した場合のみ `Segmenter.feed` で進行中の発話を確定して `origin` を再同期します。
- 再生停止時に IO コールバック自体を止めるデバイスに対処するため、0.25 秒周期のタイマから `checkForPause` を呼び、`> 0.95 秒` コールバックがない系統をフラッシュして末尾発話を確定します。
- 任意の **WAV 録音**（`Recording`）は VAD で無音を削る前の `signal` キュー上で動作します。各系統の 16 kHz 波形を 4096 サンプル（約 256 ms）単位のブロックへ加算合成し、入力間のコールバック到着差を吸収するため末尾 2 秒分（`32,000` サンプル）をメモリに保持してから `[-1, 1]` にクリップして 16-bit PCM WAV へ書き出します（`O_EXCL | O_NOFOLLOW | O_CLOEXEC`・`0600` 権限）。入力間遅延が書き出し済み位置を超えた場合（`start < written`）は、そこまでの録音を保護したままエラー停止します。

---

## 4. VAD 区間分割とウィンドウ ASR の抜け回復

### Silero VAD によるエンドポインティング（[`Engine.swift`](../Sources/Engine.swift)）

各系統の Silero VAD v6.2 は 512 サンプル（32 ms）フレームごとに確率を算出し、2 閾値ヒステリシスと適応的な無音判定で発話区間を切り出します。

| パラメータ | 値（32 ms フレーム単位） | 時間換算 | 役割 |
| --- | --- | --- | --- |
| `onset` / `continuation` | `p >= 0.47` / `p >= 0.31` | — | 突発ノイズを弾きつつ発話末尾の途切れを抑えるヒステリシス |
| `preRoll` / `nextPreRoll` | `9` / `8` | 288 ms / 256 ms | 発話頭の弱い子音を欠損させないための先行保持 |
| `trailing` | `6` | 192 ms | 発話終了判定後に残す末尾余白 |
| `minimumVoiced` / `minimumAtStop` | `4` / `3` | 128 ms / 96 ms | 128 ms 未満のノイズ除外（手動停止時は 96 ms から確定） |
| `pauseFrames`（マイク / 再生音） | `19` / `24` | 608 ms / 768 ms | 通常の無音確定時間 |
| `pauseFrames`（`joinShort`） | `38`（発話長 `< 125` の間） | 1.216 秒（`< 4.0 秒`） | マイク以外の自動言語モードで有効。短すぎる断片による言語誤判定を防ぐ |
| `pauseFrames`（長発話時） | `9`（バッファ `>= 260` 以降） | 288 ms（`>= 8.32 秒`） | 上限接近時に短い息継ぎで分割しやすくする |
| `limitFrames` / `trimFrames` | `456` / `86` | 14.592 秒 / 2.752 秒 | 最大区間長。末尾 2.752 秒内の最小エネルギーフレーム中央で分割し残余を次区間へ引き継ぐ |
| `firstDraft`（途中認識間隔） | `40` | 1.28 秒 | ライブ途中認識の送出周期（`voiced >= 4` かつ `quiet < 6`） |

### ウィンドウ ASR と打ち切り・反復からの回復

Cohere Transcribe 2 はウィンドウ単位でデコード（`transcribe_run`）します。単語タイムスタンプ（`TRANSCRIBE_TIMESTAMPS_WORD`）は Nemotron が区間内に複数話者を検出した場合にのみ有効化し、単一話者区間での計算コストを省きます。

確定発話（`>= 38,400` サンプル / 2.4 秒）で `TRANSCRIBE_ERR_OUTPUT_TRUNCATED`・`TRANSCRIBE_ERR_OUTPUT_REPETITION`・`transcribe_was_truncated`、または独自の周期反復検知（`Recognition.repeating`: 周期 2〜32 文字が `>= max(40, 5 × 周期)` 文字連続）が発生した場合、`Decoder.decode` は最小エネルギーの 20 ms 窓（`quietCut`、320 サンプル刻み）で PCM を再帰二分割し、最大 `splitsLeft = 2` 階層（最大 7 回デコード）まで再認識して単語時刻を `cut / 16` ms シフト結合します。途中認識は `splitsLeft = 0` とし、確定処理と競合させません。

### 途中結果を根拠とした抜け回復（`PhraseReview`）

ウィンドウ型 ASR では、発話が伸びて確定テキスト全体の文字数が増えているにもかかわらず、途中結果で安定して出現していた一文が確定時に丸ごと欠落することがあります。`PhraseReview` は推論キュー上で発話ごとに正常な途中結果の正規化英数字列（`hints`）を保持し、確定時に次のいずれかを満たすと再認識を発動します。

1. **大幅な短縮（`shrank`）**: 確定長以下の過去ドラフトから `lost >= 5` かつ `new <= 0.75 × old` または `lost >= 12`（空になった場合は `>= 3`）の減少。
2. **先行文の脱落（`displaced`）**: 連続する 2 回のドラフトで維持された 8 文字以上の接頭辞（`b.key.starts(with: a.key)`）が確定時に `lost >= 7` かつ（半数以上または 12 文字以上）消失。
3. **発話量に対する極端な疎出力（`sparse`）**: 音声長 `>= 5.0 秒`・VAD 有声長 `>= 3.0 秒` に対して 1 秒あたり `< 1.6` 文字未満。

2.4 秒以上の発話で該当すると、`PhraseReview.resolve` は上限予算（`remaining = 6 - 2 × original.splits`）の範囲内で区切り位置を変えて再デコードします（VAD 有声フレーム `< 4` の無音断片はスキップ）。

- `.around(cuts)`: 脱落したドラフトの終端（および一致が残る最後の接頭辞終端）を境界に据え、中点分割で欠落文を分断しないようにする。
- `.halves` / `.thirds` / `.quarters`（12 秒以上かつ有声 8 秒以上の疎出力時）: `quietCut` でエネルギー最小点に境界を置く。

再認識結果が採用されるのは、完了かつ非反復で文字数が `>= 3`（疎出力のみなら `>= 5`）増え、元の確定文と `>= 75%` の順序一致を保ちつつ、脱落したドラフトとの一致度も改善した場合のみです（2 回目の試行では脱落ドラフトの `>= 75%` カバーを要求）。**途中結果の文字列を直接つぎはぎすることはせず**、必ず PCM からの再デコード結果のみを採用します。回復できなかった場合は `incomplete` フラグとメモリ上の比較用 `reference` のみを保持し、確認用 UI に提示します。

---

## 5. 話者分離と単語・話者のアラインメント

### Nemotron 3 のライブ／オフライン入力設計（[`Speakers.swift`](../Sources/Speakers.swift)）

Nemotron 3 Diarization は過去の音声コンテキストを内部状態に持つため、伸び続ける途中認識のたびに同じ音声を再投入すると話者統計が破綻します。DownEcho ではライブとファイルで投入方式を分けています。

- **ライブ経路（`TRANSCRIBE_NEMOTRON3_DIAR_PRESET_LOW_LATENCY`）**: `Nemotron.identify` が系統ごとの単調増加 `Prefix(id, zero, count)` を管理します。
  - 途中認識では、`limitFrames` による強制カットの影響を受けない確定済みプレフィックス上限 `Segmenter.safePrefix = (456 - 86) × 512 = 189,440` サンプル（11.84 秒）までの未投入差分だけを渡します。
  - 確定時に残りの末尾と 1 回限りの 1.2 秒（`19,200` サンプル）無音先読みパディング（`Self.lookahead`）を投入して遅延出力を引き出し、`positions[track]` を `pcm.count + 19_200` 進めます。
  - これにより、途中認識の有無にかかわらず Nemotron が受け取るサンプル列は完全に一致します。
- **ファイル経路（`TRANSCRIBE_NEMOTRON3_DIAR_PRESET_VERY_HIGH_LATENCY`）**: リサンプリング済み波形を自然無音ごと先頭から 1 度だけ `appendFile` に投入し、`processed_ms`（`coveredMS`）を進めます。確定発話は `filePhrases` に保留し、`ceil(phrase.end × 1000) <= coveredMS`（または終了フラッシュ時）になってから取り出してアラインメントするため、メディア時刻の一致とセマフォによるメモリ上限を両立できます。
- **区間の高速抽出**: Nemotron が返す話者別・時刻順の区間列に対し、`Nemotron.turns` は話者 ID `1...8` ごとに二分探索で `[start, end)` を切り出します（`O(S log N)`）。

### 自動言語モードの日本語タイミング補完（`TimedWord.refine`）

`language == .auto` では、複数話者の日本語発話全体に 5 未満の粗い単語タイムスタンプしか付かないことがあります。`timing == true`・`alignment.count < 5`・`text.count >= 6` かつ仮名文字を含む場合、`Decoder.decode` はタイミング取得専用の補助パス（`language = .ja`、`splitsLeft = 0`）を 1 回実行します。`TimedWord.refine` は元の自動モードの文字列を一切書き換えず、`CollectionDifference` で英数字・仮名漢字列が `>= 80%` 一致する位置から単調増加な `(start, end, characterOffset)` アンカーだけを借用します（オフセット指定により、文中の繰り返し語への誤対応を防ぎます）。

### 単語・話者割り当てと Viterbi 平滑化（`SpeakerAlignment`）

Cohere のアラインメントヘッドは句読点や稀な文字を落とすことがあるため、`SpeakerAlignment.split` は `result.text` を唯一の本文ソースとし、単語時刻は分割位置の決定にのみ使います。

1. **語中分割の抑止（`insideWord`）**: 英単語・アポストロフィ短縮形、連続カタカナおよび長音符（`ー`）、数値＋助数詞（`人個枚時分秒回本歳件円年月日`）、小書き仮名、および句読点直前での分割を禁止します。
2. **同時発話（オーバーラップ）の判定（`active`）**: 各単語区間 `[w.start, w.end)` で話者ごとの重なり時間を集計し、第 2 話者以降を同時付与するのは次の両方を満たす場合に限ります。
   - `other >= 0.65 * best`
   - 第 1 話者との真の同時重複時間が `together >= min(120, max(10, wordMs / 2))` ms かつ `together >= 0.5 * other`
   これにより、1 単語を跨ぐ単なる話者交代を同時発話と誤認するのを防ぎます。
3. **Viterbi 法による平滑化（`stabilize`）**: 1 つの VAD 発話内の候補区間列に対し、観測との不一致時間と切り替えペナルティの総和が最小となる話者列を求めます。
   - **状態空間**: 出現した全単一話者に加え、持続的な同時発話（区間長 `>= 1200 ms`、真の同時重複 `sharedMS >= 900 ms` かつ区間長の `>= 60%`、英数字・文字 2 文字以上）のみ複数話者状態を許可します。
   - **出力コスト**（不一致時間［秒］）: 完全一致は `0`、短い重なりに含まれる単一話者は `0.24 × d`、持続的重なりに含まれる単一話者は `0.60 × d`、それ以外の不一致は `1.0 × d`。
   - **遷移ペナルティ**（秒換算。観測が複数話者の区間へ入る場合は `+0.18` 加算）:

     | 境界条件 | 切り替えコスト（秒） |
     | --- | --- |
     | 文末記号の直後（`。！？.!?…」`） | `0.12` |
     | 単語間ポーズ `>= 230 ms` | `0.16` |
     | 読点・区切り記号の直後（`、，,;:`） | `0.24` |
     | 持続的同時発話の前後、またはポーズ `>= 130 ms` | `0.42` |
     | 無ポーズの文中（英語等 / 日本語） | `0.55` / `1.05` |

   - 最適経路上で同一状態が連続する区間は 1 つの `Line` に結合します。
4. **ライブ途中表示での話者提示（`previewLabels`）**: 途中認識の段階で ASR の単語境界より先に Nemotron が末尾 1.8 秒以内に `>= 160 ms` の別話者を検出した場合、テキストを無理に分割せずプレビュー行のラベルに最大 2 話者まで追加表示します。

---

## 6. 表示最適化・同期再生・書き出し・音声入力

- **高頻度状態の分離**: 入力メータ（60 ms 間隔 / 最大約 16 Hz の `InputLevels`）、経過時間・メモリ統計（`SessionStatistics`）、50 ms 周期の再生位置（アクティブ区間変化時のみ通知する `PlaybackCursor`）を本文とは別の `ObservableObject` に分離し、文字起こし一覧の不要な再描画を抑えます。
- **差分段落レイアウト（[`TranscriptLayout.swift`](../Sources/TranscriptLayout.swift)）**: 画面表示では同一の `(session, track, 非空 speakers)` が続く確定キューを最大 16 件・420 UTF-16 コード単位まで `TranscriptBlock` にまとめます（`incomplete` 警告付きキューは独立ブロックにして確認対象を明示）。`DraftRows` が複数系統の途中行 ID を管理し、`TranscriptChanges`（直近 32 件の変更履歴）から変化した末尾だけを差分再構築します。同期再生・編集・SRT 書き出しでは元の `Line` キュー単位を維持します。
- **同期再生と SRT ラウンドトリップ（[`Replay.swift`](../Sources/Replay.swift), [`Subtitles.swift`](../Sources/Subtitles.swift)）**: `MediaClip.active(at:)` は二分探索と `maxCueLength` による後方走査で同時発話を含むアクティブ区間を取得します。ファイル保存は `PrivateOutput.save`（`O_EXCL | O_NOFOLLOW | 0o600` の一時ファイル＋アトミック `rename`）で行い、SRT 書き出し時は事前に `Subtitles.validateExport` で再パース検証します。読み込み（`Subtitles.read`）は上限（8 MiB・25,000 件・16,384 バイト/件・150,000 改行・1 件 8 話者まで、`O_NOFOLLOW`）を強制し、VAD や話者分離を再実行せず系統・話者名を復元します。
- **⌘ 2 回押し音声入力（[`Dictation.swift`](../Sources/Dictation.swift)）**:
  - `CommandTaps` はグローバル `.flagsChanged` で左右同一の Command キー 2 回押し（押下 `<= 0.29 秒`、間隔 `<= 0.36 秒`、合計 `<= 0.55 秒`）を判定します。`CGEventSource.counterForEventType(.combinedSessionState, ...)` によるキー押下・クリック総数の変化を比較するため、入力文字を監視せずにショートカットやクリックを除外できます。
  - `DictationTarget` がフォーカス中の `AXUIElement`（PID・ウインドウ・ドキュメント・要素の一致）を検証し、セキュア入力（`IsSecureEventInputEnabled()` / `kAXSecureTextFieldSubrole`）を拒否します。音声入力のテキストは独立した `DictationBuffer` で処理し、開いている文字起こしや WAV 録音には混ぜません。
  - `PasteQueue` が修飾キー解除を待ってメインキュー上で直列に貼り付けます。`TemporaryPasteboard` は既存クリップボードを退避（`TransientType` / `ConcealedType` / `AutoGeneratedType` または 16 MiB 超が存在する場合は中断）したうえで、認識文に `TransientType` と `ConcealedType` を付与（`currentHostOnly`）して書き込み、対象 PID へ `⌘V` を送信（`postToPid`）し、未変更なら 550 ms 後に元のクリップボードを復元します。

---

## 7. 既知の制約と設計上のトレードオフ

- **単一ミックス系統での同時発話**: 1 つの通話アプリ内の複数相手は単一トラックとして取得されます。持続的な重なりには複合ラベル（`話者 1＋話者 2`）を付けられますが、単一チャンネルの ASR では重なった発話の一方が欠落する場合があります。
- **話者番号のスコープ**: 話者 ID（`1...8`）は `(session, track)` 単位のローカル番号であり、声紋の永続保存や別セッション・別系統を跨いだ再同定は行いません。
- **ブラウザタブの分離不可**: 同一の Core Audio ヘルパープロセスで音声を再生する複数タブは 1 つのアプリ系統として扱われます。
- **Viterbi 平滑化と短い相づち**: 無ポーズの文中切り替えコストを高め（日本語 `1.05 秒` / 英語等 `0.55 秒`）に設定しているためラベルのちらつきは抑えられますが、短い相づち（「うん」「yeah」等）が前後の話者に吸収されることがあります。
- **WAV 同期の遅延許容幅**: `Recording` の整列リングは 2 秒分のため、複数入力間の遅延差が書き出し済み位置を超えると録音は安全停止します（そこまでの音声は保持）。
- **非サンドボックス構成**: Core Audio プロセスタップ、グローバルなアクセシビリティ音声入力、およびローカルビルド運用との制約から App Sandbox は無効としています。代わりに、実行時通信コードの排除・ビルド時 SHA-256 固定同梱・`0600` ファイル出力・クリップボード保護によってローカル完結性を担保しています。

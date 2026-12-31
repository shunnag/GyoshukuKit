# WriterOptions リファレンス

[README の設定一覧](../README.md#よく使う設定)を補う全項目の表です。[WriterOptions.swift](../Sources/GyoshukuKit/API/WriterOptions.swift)の公開設定に対応し、設定値は `Sendable` です。形式 ID・preset・互換性は[形式リファレンス](formats.md)を参照してください。

## 全オプション

| `WriterOptions` | 既定値 | 意味 |
|---|---|---|
| `compressionMethod` | `.deflate` | ZIP の `.stored` / `.deflate` / `.bzip2` / `.lzma` / `.zstd` / `.xz` / `.ppmd` |
| `sevenZipMethod` | `.lzma2` | 7z の `.lzma2` / `.lzma` / `.deflate` / `.bzip2` / `.ppmd` / `.copy`。追加・再圧縮・7z への rewriter に適用 |
| `sevenZipSolid` | `.off` | `.on(blockSize:filesPerBlock:)` で入力順に非空ファイルを一つの folder にまとめる。nil は[solid の既定上限](formats.md#solid-と-filter) |
| `sevenZipFilter` | `.none` | `.auto` / `.bcjX86` / `.arm64` / `.delta(distance: 1...256)`。圧縮前の変換 |
| `lhaMethod` | `.lh5` | LHA の `.lh5` / `.lh6` / `.lh7` / `.stored`。新規追加・LHA への rewriter に適用。updater が運ぶ既存 member の byte は保持 |
| `lhaLevel` | `6` | LHA の探索量 `1...9`。既定の LH5 出力 byte は従来と同じ。stored は探索しない |
| `deflateLevel` | `6` | ZIP / 7z Deflate / tar.gz / 単独 gzip の zlib level `0...9` |
| `bzip2Level` | `9` | ZIP / 7z BZip2 / tar.bz2 / 単独 bzip2 の block size level `1...9`（100,000〜900,000 byte） |
| `zstdLevel` | `3` | tar.zst / 単独 .zst / ZIP method 93 の自前 encoder preset `1...19`。参照 encoder の同じ数値と探索量・圧縮率は一致しない |
| `ppmdLevel` | `6` | ZIP / 7z PPMd の order / model memory preset `1...9`。[preset 表](formats.md#ppmd)を参照 |
| `ppmdOrder` | `nil` | preset の order を上書き。ZIP は `2...16`、7z は `2...32` |
| `ppmdMemoryMiB` | `nil` | preset のモデルメモリを MiB 単位で上書き。ZIP は `1...256`、7z は encoder が対応する `1...1024` |
| `lzmaLevel` | `nil` | tar.xz / 7z LZMA2 / ZIP XZ は nil なら従来の Apple preset-6。`0...9` は自前 encoder。ZIP / 7z LZMA と tar.lzma / tar.lz は常に自前で nil は6。単独 XZ / LZMA / lzip も同じ解決 |
| `lzmaExtreme` | `false` | 自前 LZMA の探索量を増やす。tar.lzma / tar.lz / 単独 LZMA・lzip は nil でも使い、他はレベル指定時だけ |
| `prefersSpeed` | `false` | 速さ優先。並列 Deflate、Zstandard、LZFSE、既知サイズの XZ / LZMA2・lzip・単独 LZ4 の片を小さくし、7z solid の圧縮時の既定上限を16 MiBにする。[分割規則](#速さ優先) |
| `memoryLimit` | `nil` | 自前 LZMA / Zstandard と ZIP / 7z BZip2 の圧縮予約の予算（byte）。物理メモリの50%との小さい方を使い、nil は50%。自前 LZMA / Zstandard は一つも入らなければ `invalidOption("memoryLimit")`。BZip2 は逐次へ戻す。新しい LZMA / XZ 項目・folder窓は Apple codec の見積りも含めるが、2枠未満なら従来経路へ戻す。Apple の既存 block 経路と他の codec には適用しない |
| `useCompressionHeuristic` | `true` | 圧縮済み拡張子を ZIP Stored、既定7z Copy、既定tar.xz raw LZMA2 にする。7zの明示method/filterと7z/tar.xzの明示level/extremeは優先。[詳細](formats.md) |
| `preserveOwnerIDs` | `false` | ディスク由来の uid/gid を保存。ZIP は 0x7875、tar は数値欄（既定0、uname/gname は常に空）。Apple Archive は UID / GID を書き込む（既定は省略）。7z / LHA は true を拒否 |
| `preserveMacOSMetadata` | `false` | true はこの段階では `unsupportedOption` |
| `password` | `nil` | ZIP / 7z の暗号化出力。空文字列は `invalidOption("password")` |
| `zipEncryption` | `.aes256` | WinZip AES-256。`.zipCrypto` は従来の PKWARE 暗号 |
| `encryptsSevenZipHeaders` | `false` | 7z のファイル名を含む header も暗号化。パスワードが必要 |
| `compressionThreads` | `nil` | ZIP / 7z / LHA の項目・folder・member、Apple Archive の pbze、および圧縮 tar / 単独 gzip・bzip2・XZ・Zstandard・lzip・LZ4 の並列数 `1...1024`。項目窓は GCD constrained pool の1/4以下、メモリ予算でも制限する。ZIP / 7z BZip2 は大項目内を単一 stream spliceで並列化する。LZFSE（単独・tar）は速さ優先のみ並列化。LZMA1 / PPMd の一つの stream と LZMA_Alone / Brotli / compress は逐次。ZIP 再暗号化の鍵導出にも使用。自動は有効 logical CPU 数・物理メモリ GiB の最小値（最低1）、powerPolicy に従い削減 |
| `powerPolicy` | `.reduceInLowPowerMode` | 自動時だけ適用。Low Power Mode で削減、`.reduceInLowPowerModeOrThermalPressure` は serious / critical でも削減、`.alwaysUseAllCores` は削減なし |
| `additionPlacement` | `.end` | rewriter の追加位置。`.beginning` で従来の先頭追加 |
| `carriedTarOwnerIDs` | `.keep` | rewriter で運ぶ tar の uid/gid を維持。`.reset` で 0 にする。ディスクからの追加には `preserveOwnerIDs` を使用 |
| `editingReadLimits` | `nil` | updater / rewriter が入力書庫を読む際の KaitoKit `ReadLimits`。nil は従来どおり entry・総展開サイズを無制限にする。信頼できない書庫には有限値を指定。追加するファイルの上限ではない |

完全な書庫を開く時の展開倍率は、`WriterOptions.editingExpansionLimit` で指定できます（既定は `nil`）。全体を再び開く検査にも適用します。ZIP と LHA で新規追加分だけを切り出して照合する場合は、元の書庫と入力長が異なるため絶対上限を使います。

複数の編集readerでdecode予算を共有する場合は、KaitoKitの `ParallelDecodeMemoryBudget` を一つ作り、`ParallelDecodeMemoryBudget.$active.withValue(budget)` の範囲内でupdater / rewriterを作成・使用します。taskと子taskのdecoderが同じbudgetを共有し、既存の `ReadLimits` のlayoutは変わりません。decoderごとの上限は `parallelDecodeMemory` で指定し、不足時は直列化します。並列度を保つ場合は、この値も同時実行数に応じて配分してください。`editingReadLimits` に渡した値は入力・自己検査のreaderにも継承されます。この予算は圧縮側の `memoryLimit` とは別で、metadata・直列decode・process全体のRSSを制限しません。

`memoryLimit` は byte 単位の正の値、`compressionThreads` は公開定数 `WriterOptions.compressionThreadsRange`（`1...1024`）です。範囲外は `WriterError.invalidOption`。solid の明示的な `blockSize` / `filesPerBlock` は正の値に限ります。設定は出力・作業ファイルを作る前に検証します。各 level は、その codec を選んでいない場合も範囲検査します。

## 並列処理と出力の待機

通常tarも256 KiBの出力bufferを使い、項目別の `add` は書込前に戻る場合があります。
`finishAdditions()` / `finish()` でflushします。一括追加はcallbackの前と戻る前にもflushし、
bufferのwrite失敗は最初の未出力項目へ帰属します。updaterの末尾追加も同じbufferを使い、項目別の `add` は戻る前にflushします。

通常の自動並列数は `max(1, min(有効 logical CPU 数, 物理メモリ GiB))` です。固定のコア数上限はありません。
既定の `.reduceInLowPowerMode` と `.reduceInLowPowerModeOrThermalPressure` は Low Power Mode で減らし、後者は thermal state が serious / critical のときも減らします。
`.alwaysUseAllCores` は削減せず、明示した `compressionThreads` にはどの方針も作用しません。
削減時は `max(1, min(ceil(activeCPUs / 2), 最低性能 level の logical CPU 数))`。level が一つなら半分（切上げ）です。その後に GiB と codec のメモリ制限を適用します。
level は `hw.nperflevels` と `hw.perflevelN.logicalcpu` / `physicalcpu` の番号順（0が最高性能）で扱い、Performance / Efficiency / Super 等の名称では分類しません。
`hw.activecpu` が読めなければ `ProcessInfo.activeProcessorCount`、level が欠落・0なら全 CPU の単一 level を使います。
16-core（12+4）/ 128 GiB は通常16・削減4、10-core（4+6）/ 16 GiB は10・5、18-core（6+12）/ 36 GiB は18・9、12-core（2+4+6）は12・6、36-core（12+24）は36・18です。

writer / updater / rewriter / 単独圧縮は開始時に topology・Low Power Mode・thermal state を一度読み、内部 options コピーに固定します。途中の状態変更は片・窓の決定に作用しません。
表示には `WriterOptions.automaticCompressionThreads(powerPolicy:)` を使います。これは呼出時の自動要求値で、codec のメモリ制限と項目 / folder 窓の安全上限を適用する前です。
開始後に外部の options から再計算した値はジョブと異なる可能性があります。開始時の入力上界を固定して共有する場合は、公開 API の自動値を一度取得して `compressionThreads` に明示し、その options を writer と上界計算の両方へ渡してください。

項目 / folder 窓は `min(要求並列数, floor(GCD constrained pool / 4), floor(メモリ予算 / 一枠の予約))`（最低1）。pool は `kern.wq_max_constrained_threads`、読めなければ `max(64, 5 × activeCPUs)` を使います。
待機する外側 worker と内側の片 worker が pool を埋めないための余地です。[設計上の理由](design.md#自動並列数と電力方針)も参照してください。
出力は追加順を保ちます。`compressionThreads: 1` は同期、2以上では後続の `add` / `finish` まで出力・エラー通知が遅れる場合があります。明示的に待つには `finishAdditions(progress:)` を使います。

ZIP LZMA / XZ / Zstandard / PPMd と non-solid 7z LZMA / PPMd は16 MiB以下の項目を並列化します。ZIP / 7z BZip2 は約5 block分以下を主に項目間、それより大きい項目内は block を並列化し、完全な単一 stream に splice します。非solid・filterなしの 7z BZip2 で項目が1つだけのときは、約5 block分以下でも項目内を並列化することがあります。大項目と filter なしの 7z Copy は従来の stream 経路です。ZIP XZ と7z LZMA2 / Deflate は大項目内の block も並列化します。LHA は1 MiB超〜16 MiBの member も項目間で並列化し、内部の1 MiB境界と履歴を保持します。

ZIP deflate（ZipCrypto を除く）/ tar.gz は最大 1 MiB（速さ優先で128 KiB）ごとに raw deflate を圧縮し、直前の末尾 32 KiB を辞書に使います。
ZIP Deflate の小さい member は個別の `add(contentsOf:as:)` 呼出し間でも並列化し、出力は追加順です。
ZIP BZip2 / PPMd は一つの stream を完結させ、上記の項目間並列化（BZip2 は大項目内の splice も）を使います。ZIP XZ の既定は最大16 MiBの block を
`compressionThreads` で並列化し、一つの stream header・index・footer で包みます。一括 disk 追加も同じ経路です。
`maximumPendingInputBytes(for: .zip)` は項目窓と内側の圧縮待ちを含みます。正確な式は下の表を参照してください。大項目内の XZ block はその項目の追加終了時に全て出力します。小項目の窓は後続の追加や `finishAdditions` / `finish` まで残る場合があります。BZip2 の codec state は最大約7.6 MBと I/O buffer、
Apple XZ は thread ごとに約130 MiBと組立中16 MiBを使います。XZ の index は block 数に比例します。

ZIP の暗号化では salt が毎回変わります。圧縮失敗は後続の `add` / `finish` で通知されることがあります。
ZIP Stored / Deflate の入力上界は `compressionThreads × 1 MiB`（ZipCrypto は0）。tar.gz / tar.bz2 は未出力 chunk に組立中の入力も加え、公開 API の上界を `(compressionThreads + 1) × chunk size` とします。
Apple 経路の tar.xz の未出力 block は、並列数が2以上のとき64 KiB以下を並列数に数えず、合計で最大
`2 × compressionThreads + 1` 個です。並列数1は同時に一つだけを符号化します。
deflate / bzip2 の主なメモリは thread ごとに入力と出力（約2 × chunk size）と codec state、
Apple LZMA2 は16 MiBの片を使うと thread ごとに約130 MiBです。待機中の取消しは50 msごとに確認します。
Apple 経路の tar.xz の待機中の入力と組立中の入力の上界は、解決した並列数を `t` として `t × 16 MiB + 4 MiB` です。`t` が2以上なら、さらに `(t + 1) × 64 KiB` を加えます。
この入力の上界は codec state と出力を含みません。小さなファイルの多い tar.xz は従来より5–12%大きくなります。
tar.bz2 の chunk は内部 block size の5倍です。level 9 は4,500,000 byteごとの独立streamとなり、
thread ごとの入力・出力約9 MBとcodec state約7.6 MBで合計約16.6 MB（約15.8 MiB）を使います。最初の chunk が未投入のまま終端に届いた場合は、その中で block を並列圧縮することがあります。

## 速さ優先

`WriterOptions(prefersSpeed: true)` は、圧縮率の一部を引き換えに独立した圧縮片を増やします。
既定の `false` は従来の圧縮率・出力 byte を保ちます。どちらのモードも、片境界と solid folder の
区切りは方式・level・既知入力サイズだけで決まり、thread 数・CPU 構成・電力状態・メモリに依存しません。
例外として、ZIP Zstandard は独立 frame の作業メモリが足りない場合に単一 frame へ戻ります。
並列数1でも片幅は変わりません。速度の改善は保証されず、圧縮率や展開速度が下がる場合があります。

ZIP（ZipCrypto を除く）・7z Deflate、gzip（単独・tar）は128 KiBごとに分け、直前の32 KiBを引き継ぎます。
ZIP は Stored への自動切替があるため、入力上界は従来の1 MiB幅で見積もります。
単独 LZ4 の独立 block は入力長が8 MiB以下なら256 KiB、32 MiB以下なら1 MiB、その他は4 MiBです。
総サイズ不明の tar.lz4 は4 MiBのままです。

ZIP XZ の entry、7z LZMA2 の非solid entryとサイズ確定後のsolid / filter folder、単独 .xz の
既知入力サイズを S、従来の片を P とすると、片は `max(2 MiB, min(P, roundUp(S / 16, 1 MiB)))`。
P は Apple と辞書16 MiB以下の自前 encoder が16 MiB、大辞書は3 × 辞書です。
S = 0 / 不明なら P を使います。1 MiB未満の入力も片の上限は2 MiBで、空の片を追加しません。

| S | 不明・0 | 1 MiB | 10 MiB | 64 MiB | 256 MiB | 1 GiB |
|---|---:|---:|---:|---:|---:|---:|
| P = 16 MiB の XZ / LZMA2 | 16 MiB | 2 MiB | 2 MiB（5片） | 4 MiB（16片） | 16 MiB | 16 MiB |
| level 6 lzip（辞書8 MiB、P = 24 MiB） | 24 MiB | 8 MiB | 8 MiB | 8 MiB | 16 MiB | 24 MiB |

単独 .lz の lzip member も同じ式で、下限を `max(2 MiB, 辞書)`、P を `max(16 MiB, 3 × 辞書)` にします。
辞書そのものは縮小しません。tar.xz / tar.lz は compressor 作成時に総 tar サイズが確定しないため、
速さ優先でも従来の片・member幅と packing を保持します。逐次追加で見えてきたサイズから再計算しません。

7z solid の LZMA1 / LZMA2 / PPMd / BZip2 / Deflate は、`blockSize: nil` の上限を16 MiBにします。
明示 `blockSize` と `filesPerBlock` はそのまま使います。ファイルを folder 間に分割せず、上限超の
ファイルは単独 folder にします。Copy の既定上限は従来どおりです。

単独 .lzfse と tar.lzfse は総サイズによらず128 KiBごとに辞書をリセットして並列符号化し、
一つの stream に収めます。tar の追加終了時に端数も一度出力します。反復の多い入力では、
既定モードで非常に小さくなるため、圧縮後のサイズを比較すると増加率が大きくなる場合があります。
Apple Archive の pbze には影響しません。

Zstandard（単独・tar）の片上限はレベル1...5で256 KiB、6...19で512 KiBです。
ZIP Zstandard は entry がこの上限を超えると独立 frame を並列符号化し、
入力順に連結します（[RFC 8878 §3.1](https://www.rfc-editor.org/rfc/rfc8878.html#section-3.1)）。
上限以下の entry と既定モードは単一 frame。各 frame は content size と checksum を持ち、
AES / ZipCrypto の暗号化対象にも含まれます。KaitoKit・7zz・zstd CLIで連結を検証しています。

`LZMAWriterConfiguration` は実際の片を入出力予約に使います。複数 entry の共有窓は従来幅を
安全側に予約し、7z folder 窓の最大片数は下限2 MiBで数えます。入力サイズを受け取らない公開
`maximumPendingInputBytes(for:)` は、速さ優先の ZIP XZ / lzip では最小片で解決した並列数と
従来幅の積を使う保守的な上界です。ZIP Zstandard は `max(e, frame 並列数 × frame 幅)`。
実際の片は予算に応じて変更せず、収まらなければ codec の従来の memoryLimit エラーを返します。

## Pending input の意味

`maximumPendingInputBytes(for:)` は検証済み options に対する、待機中の入力 byte の上界です。codec state・圧縮出力・XZ index を含む RSS の上限ではありません。solid / filter 付き 7z は、組立中と圧縮待ちの folder の入力も、メモリと disk のどちらにあっても数えます。圧縮出力は1 MiBまでメモリ、それを超えると unlink 済み disk spool に保持します。

ZIP / 7z BZip2 の片の目標幅は入力サイズに応じて1〜5 block相当です。`B = 100000 × level − 19`、既知サイズを S byte とすると `B × min(5, max(1, floor(ceil(S/B)/32)))`、サイズ不明なら B です。目標幅と8 MiB cap の強制切断は1スレッドと並列で共通です。大入力の1スレッドも有界 buffer を使うため、ZIP / 非solid 7z BZip2 の上界は最低16 MiB（従来0）です。小さい既知入力では従来の逐次 codec を使い、実際の待ち入力は0の場合があります。

以下で `t` は対応経路が解決した並列数、`p` は LZMA2 の片サイズ、`e` は項目窓（2枠以上なら `窓の枠数 × 16 MiB`、逐次なら0）、`b` は BZip2 内側の入力上界 `(内側並列数 + 1) × 8 MiB`（1スレッドも含む）です。

| 形式・方式 | 入力の上界 |
|---|---|
| ZIP Stored / Deflate | `compressionThreads（自動解決後）× 1 MiB`。ZipCrypto は 0 |
| ZIP LZMA / Zstandard / PPMd | `e`（速さ優先の Zstandard は `max(e, frame 並列数 × frame 幅)`） |
| ZIP BZip2 | `max(e, b)` |
| ZIP XZ | `max(e, (t + 1) × p)` |
| tar / LZMA_Alone / Brotli / compress / Apple Archive | 0 |
| LZFSE（単独・tar） | 速さ優先は `t × 128 KiB`、既定は0 |
| tar.gz / tar.bz2 | `(compressionThreads（自動解決後）+ 1) × chunk size` |
| tar.xz（自前） | `t × p + 4 MiB` |
| tar.xz（Apple） | `t × 16 MiB + 4 MiB`、tが2以上ならさらに `(t + 1) × 64 KiB` |
| tar.zst / tar.lz / tar.lz4 | `t × 片` / `t × member 上限` / `t × 4 MiB` |
| 通常の7z LZMA2 / Deflate | `t × p` / `compressionThreads（自動解決後）× deflatePieceSize` |
| non-solid 7z LZMA / PPMd / BZip2 / filterなしCopy | `e` / `e` / `max(e, b)` / 0 |
| 7z solid / filter | folder窓の入力上界。BZip2 は `b` と `folder枠数 × 8 MiB` も加算 |
| LHA（圧縮並列数が2以上） | `max(e, compressionThreads（自動解決後）× (1 MiB + 辞書履歴))`。逐次・stored は0 |

`maximumPendingInputBytes(for: .sevenZip)` は通常の LZMA2 が `解決した並列数 × 片サイズ`、Deflate が `compressionThreads × deflatePieceSize`（通常1 MiB、速さ優先128 KiB）、
LZMA / PPMd が項目窓の入力上界、BZip2 が項目窓と内側 splice buffer の大きい方です。filterなしの Copy は0です。
solid / filter の値は folder入力を数え、BZip2 は内側bufferも加えます。folder入力は、filter付き non-solid では16 MiB（圧縮が逐次なら1 MiB）まで、solid では1 MiBまでメモリに置き、超えた folder だけを unlink 済みの disk spool へ移します。codec stateや圧縮出力を含むRSS上限ではありません。

7z solid の窓は `枠数 × block 上限`、filter付き non-solid は `枠数 × 16 MiB` です。解決したblock上限が256 MiBを超える場合とfilterなしCopyは一枠の逐次経路を使います。分割しない単一ファイルが block 上限を超える場合、実 spool に必要な容量はそのファイルのサイズです。

folder一枠の予約は `I/O + 最大片数 × codec状態` です。LZMA1 / PPMd / Copyは最大片数1、LZMA2 / Deflateは `min(要求並列数, ceil(folder上限 / 片サイズ))` です。I/Oは入力16 MiB・出力spool 1 MiB・4 × 256 KiBです。全folderの割当codec数も `min(要求並列数, floor(予算 / codec状態))` 以下に保ちます。BZip2 は入力・出力・codec 状態の splice 予約を1スレッドにも適用します。
入力上界の式は同じですが、folder枠数の増加により値が増える場合があります。物理16 GiB・要求12・既定level・予算8 GiBでは、64 MiB solidのLZMA2は320→768 MiB、LZMA1は384→768 MiB、PPMd level 9の明示64 MiB solidは192→768 MiBです。filter付きnon-solidのLZMA2は80→192、LZMA1は96→192 MiBです。PPMd level 9は既定block上限384 MiBによる同期経路を維持し、既定solidは384 MiB、filter付きnon-solidは16 MiBのままです。自動値の固定16上限と項目窓の固定16上限を撤廃したため、他形式でも既定の入力上界が増える場合があります。上界はこの呼出しで一度解決した電力状態・GCD pool・各経路のメモリ制限を反映します。

`maximumPendingInputBytes(for: .lha)` は圧縮並列数 `t > 1` のとき `max(項目窓の入力上界, t × (1 MiB + 辞書履歴))`、
逐次またはstoredなら0です。出力・codec表はこの入力byte数に含みません。

## LZMA のレベルとメモリ予算

`WriterOptions(lzmaLevel: 9, lzmaExtreme: true)` は tar.xz / ZIP XZ / 7z LZMA2 の自前 encoder を選びます。
片ごとに辞書を reset し、辞書が16 MiBを超えるレベル8・9では xz の block size 規則に合わせて3倍の片を使います。
ZIP LZMA は entry ごと、7z LZMA は folder ごとに一つの stream を符号化し、片に分けず項目・folder間を並列化します。
ZIP 14 は EOS と general purpose bit 1 を付けます。7z は folder の既知サイズを使い EOS を省略します。

自前 LZMA2 の実際の並列数 t は `t × (encoder memory + 2 × 片サイズ)` が
`min(memoryLimit（nil は物理メモリの50%）, 物理メモリの50%)` 以下になる最大数に制限します。
要求した並列数を上限とし、1個分も入らなければ書庫を作る前に `WriterError.invalidOption("memoryLimit")` を返します。
メモリ不足で宣言辞書を縮小しません。自前 tar.xz は小さい block も t 個の枠に数えます。
自前 LZMA2 と lzip では、片が少なく t に余裕がある場合、同じ片の辞書探索に空き枠を一つ使うことがあります。
追加の作業領域はその枠の encoder 予算以下に制限し、片の境界・辞書サイズ・出力バイト列は変更しません。
入力の上界は自前 tar.xz が `t × 片 + 4 MiB`、通常の7z LZMA2 が `t × 片`、
ZIP XZ が `(t + 1) × 片` と項目窓の入力上界の大きい方です。solid / filterはfolder窓の上界を使います。

| `lzmaLevel` | 辞書 MiB | LZMA2 encoder MiB | 片 MiB | LZMA2 1 thread の予算 MiB | raw LZMA1 の同期予算 MiB |
|---|---:|---:|---:|---:|---:|
| 0 | 0.25 | 5 | 16 | 37 | 19 |
| 1 | 1 | 10 | 16 | 42 | 25 |
| 2 | 2 | 17 | 16 | 49 | 32 |
| 3 | 4 | 31 | 16 | 63 | 46 |
| 4 | 4 | 47 | 16 | 79 | 62 |
| 5 / 6 | 8 | 91 | 16 | 123 | 106 |
| 7 | 16 | 179 | 16 | 211 | 194 |
| 8 | 32 | 355 | 96 | 547 | 370 |
| 9 | 64 | 643 | 192 | 1027 | 658 |

64-bit の通常 preset を MiB 単位で切り上げた値です。extreme のレベル0〜3は BT4 に替わり、
それぞれ1 / 4 / 8 / 16 MiB増えます。raw LZMA1 の予算は range buffer の最大16 MiBと I/O を含みます。
短い入力では encoder の実確保が減りますが、検証・並列数解決は表の完全な辞書で行います。
Apple の nil レベル経路は従来の byte と16 MiB境界を維持し、この予算で並列数を変えません。

## lzip と LZ4

lzip の並列数は `t × (raw LZMA1 encoder memory + 2 × member 上限)` が
`min(memoryLimit（nil は物理メモリの50%）, 物理メモリの50%)` 以下になるよう制限します。
既存の LZMA 経路と同じく、辞書を縮めず、一つも入らなければ `invalidOption("memoryLimit")` を返します。
level 0 / 6 / 9 の member 上限は16 / 24 / 192 MiBです。
`maximumPendingInputBytes(for:)` の入力上界は lzip が `t × member 上限`、LZ4 が `t × 4 MiB`、
LZFSE は速さ優先で `t × 128 KiB`、既定の LZFSE と LZMA_Alone / Brotli / compress は0です。Apple Archive は圧縮を framework に委ねるため、この上界も0です。codec 内部の辞書・bufferと出力はこの値に含みません。

## thread ごとに残す作業領域

LH5 / LH6 / LH7 と Zstandard の encoder は、一致探索の表などの作業領域を圧縮した thread に一つ残し、同じ thread の次の圧縮で使い回します。
小さい項目が続く時に、毎回の確保と消去を省くためです。thread が終わると解放します。

| encoder | 1 thread が保持する量の上限 |
|---|---|
| LH5 / LH6 / LH7 | 1.125 / 1.5 / 2 MiB |
| Zstandard level 1 / 2–3（既定） / 4–5 | 約 3.6 / 4.2 / 5.3 MB |
| Zstandard level 6 / 7–8 / 9–12 | 約 10.8 / 13.4 / 23.4 MB |
| Zstandard level 13–15 / 16–19 | 約 10.0 / 14.2 MB |

表の寸法から計算した値で、実測ではありません。圧縮が終わった後に残る分なので、`memoryLimit` による並列数の計算と `maximumPendingInputBytes(for:)` には含まれません。

## Zstandard のメモリ予算

Zstandard の通常の片はレベル1...12が4 MiB、13...19が8 MiBです。速さ優先はレベル1...5が256 KiB、6...19が512 KiBです。
実際の並列数 t は encoder の見積りと入力・出力二片、framing の余白がメモリ予算に入る最大数です。
`maximumPendingInputBytes(for: .tarZstd)` は組立中を含め `t × 片`。ZIP Zstandard の既定は entry 内で単一 frame を逐次出力し、項目窓の入力上界は `e`。速さ優先では `max(e, frame 並列数 × frame 幅)` です。

# GyoshukuKit の試験

`swift test` が走らせる XCTest の target は `GyoshukuKitTests/`、試験が読む書庫は `Fixtures/`。
書き込み速度の計測は別 package の [Benchmarks](../Benchmarks/README.md) で行う。
ビルド要件・CI・大容量検証の入口は[開発と検証](../Documentation/testing.md)を参照する。
説明はこの file に置く（target の directory の中の `.md` は SwiftPM が未処理の file として警告する）。

容量制限下の直列実行では `GYOSHUKU_TEST_EPHEMERAL_OUTPUT=1` で成功caseの生成物をcase終了時に削除できます。
`GYOSHUKU_TEST_OUTPUT_ROOT` で生成物のrootを指定できます（既定は `.build/verification`）。
`.build`をsymlinkにした実行では、このrootを実pathで指定するとURL比較もsymlink展開に影響されません。
失敗caseの生成物は残します。`GYOSHUKU_TEST_SCRATCH_LIMIT_BYTES` を指定すると、4 GiBを実書込する
ZIP64サイズ往復・圧縮サイズ境界（必要各5 GiB）、ZIP64 offset再構築・descriptor拒否（必要各12 GiB）、
4 GiB sparse書庫のlegacy比較（必要16 GiB）は、上限未満なら理由付きでskipします。
未指定の通常suiteと既存のopt-in条件は変えません。実行記録ではこの追加skipを明示してください。
ephemeral設定では50回の圧縮tar編集試験も、検証済みの古い非圧縮oracleを各stepで削除します。
adopted snapshotの検査に使う圧縮書庫は保持し、50回の操作と比較は全て実行します。

## 配置

- `Zip/`・`Tar/`・`CompressedTar/`・`SevenZip/`・`LHA/`・`AppleArchive/`・`Compression/`・`Editing/`・`Writer/` は、試験する型のある
  `Sources/GyoshukuKit/<Dir>/` に合わせる。全形式を公開 API で書く試験は `Writer/`、rewriter・名前の予約・
  spliced output など形式をまたぐ編集は `Editing/` に置く。
- `Probes/` は、中の試験がすべて opt-in で、既定の `swift test` では skip する計測の class（`*BenchmarkTests`・計測の `*ProbeTests`・
  `WriterOutputBaselineTests`）。opt-in でも正しさを見る試験（`*LargeOffsetTests`・`TarUpdaterOracleTests`・`*InteropTests`）は
  形式の directory に置く。既定で走る試験の fixture を使う計測は、その class に置く（`TarEditPlanTests`・`SegmentedRelocationTests`・
  `ZipRecordLengthTests`・`LiveNameCheckTests`・`MulticoreWriterTests` に一つずつある）。`ArchiveRewriterProbeTests`・
  `ArchiveRewriterSourceProbeTests`・`ZipUpdateProbeTests` は公開 API の `probe` を調べる既定の試験で、計測ではない。
- 一つの file に一つの XCTestCase を置き、file 名を class 名にする（`swift test --filter X` と `X.swift` が一対一）。
  例外は形式ごとの三つの class を束ねる `CompressedTar/CompressedTarSpliceDeterminismTests.swift`。
- `Support/` は一段のまま置く。`TestPaths` がこの位置から package の root を求める。

## Support/ の道具

| file | 役割 |
|---|---|
| `TestSupport` | 固定の日時、`directory(label)`・`work(in:)`、時刻帯の切替え（`withTimeZone`）、async の試験で semaphore を待つ `wait`、stderr への `report`、外部ツールの `run`、`assertKaitoKitRoundTrip` と `ExpectedEntry` |
| `TestPaths` | package の root・`Tests/Fixtures`・`.build/verification` の場所 |
| `ReferenceTool` | 外部ツールの path の一覧と、起動・終了値の検査・log の保存をまとめた `run` |
| `OptInGate`・`ScaleProbe` | opt-in の門（下の表）と、計測の負荷待ち・TSV の行・時間の閾値 |
| `CodecBenchmark` | codec の計測（`*BenchmarkTests`）が共有する、release build の確認・繰返し・level と入力の選択・時計・行の書式・入力 |
| `ZipTestSupport`・`TarTestSupport`・`SevenZipTestSupport`・`LHATestSupport`・`EncryptionTestSupport` | 形式ごとの fixture と `verify`（外部ツールと KaitoKit の往復で照合） |
| `ZipEditTestSupport`・`TarEditTestSupport`・`CompressedTarTestSupport`・`SevenZipEditSupport`・`LHAUpdateSupport` | 編集の試験の fixture・操作の列・照合 |
| `ZipBytes`・`TarBytes`・`SevenZipBytes`・`EncryptedSevenZipHeader`・`LHABytes`・`LHAHeaderBuilder`・`TestBytes` | 製品の serializer を使わず、公開の format の表から読む byte 検査器と組み立て。`ZipBytes.payloadRange(at:)` は local record の本文の範囲、`TestBytes` は little endian の読取と SHA-256 の 16 進も持つ |
| `LegacyZipRebuild` | c0df9fb の ZIP 再構築を byte 比較の oracle として固定したもの。現行の実装に合わせて直さない |
| `IOEvents` | 製品の task-local の I/O 観測点に渡し、読み書きの範囲と量を記録する |
| `ArchiveTestDisk` | hdiutil で作る FAT32・ExFAT・HFS+ の disk image（作れなければ skip） |
| `ByteAssertions`・`TestCorpus`・`ArchiveFormat+Testing` | 大きな file の chunk ごとの比較、seed を固定した byte 列と乱数（`XorShift64`・`LCG`）・繰返しの列、形式ごとの拡張子 |
| `SingleStreamTestSupport` | 単独 stream の実ツール復号、decoder と bsdtar の pipe、lzip trailer の独立検査 |
| その他 | `SevenZipExternalOracles`・`CompressedTarCompatibility`・`SevenZipProbePayload`・`BatchAdditionTestSupport`・`AdditionProgressTestSupport` |
| `SevenZipSolidFilterSupport` | 小さい Mach-O 相当の入力、solid / filter の必須7zz t / l / x と KaitoKit 往復、folder 数・substream CRC の照合 |
| `FilterSpeedReference` | speed2 最適化前の Delta / BCJ、LHA CRC-16、LH5 bit結合、LZWを残した差分試験の参照。製品側の高速経路を再利用せず、出力互換性を守る |

`swift test --filter FilterSpeedDifferentialTests` は Delta の全距離1〜256と1〜4 byteを含む分割、
BCJ の密な E8/E9・BL/ADRP と奇数開始位置、CRC の長さ・整列・初期値、LH5 の全端数1〜7 bit、
LZW の maxbits 12〜16・幅変更・CLEAR・EOF を参照と byte 比較する。外部ツールなしで実行できる。

## Fixtures

- `appledouble/` — ditto（Finder の圧縮）と macOS の tar が書いた AppleDouble sidecar 付きの ZIP / tar。`AppleDoubleSidecarEditingTests` が読む。
- `lha-updater/` — KaitoKit ef06e22 の LHA 書庫と manifest。`LHAUpdateSupport` が hash を照合してから使う。
- `lha-methods/` は method / level 追加前の既存 LH5 fixture 出力。`LHADefaultOutputTests` が byte 比較し、再生成しない。
- `sevenzip-edit/` — 7z の編集の 33 書庫と、期待する構造・復号の JSON。`SevenZipEditSupport`・`SevenZipHeaderSerializerTests` が読む。
- `lzma-writers/`: 自前 LZMA encoder の writer 接続前の Apple tar.xz / 7z LZMA2 / ZIP XZ 出力。`LZMAWriterDefaultOutputTests` が byte 比較し、再生成しない。
- `zip-modern/` — KaitoKit 26b84ca の XZ / Zstandard（AES・ZipCrypto 付きを含む）ZIP。`ZipModernMethodEditingTests`・`ZipReencryptionInteropTests` が読む。
- 出自と license は `Fixtures/NOTICE` と各 set の README にある。

## opt-in の試験（`GYOSHUKU_*`）

鍵が無ければ `Set <KEY>=<値> to run <class>; see Tests/README.md` で skip する。計測（✱）は
`swift test -c release -Xswiftc -enable-testing --filter <class>` で走らせる（閾値は release build の値）。
計測の行は tag と列を tab で区切って stderr に出る。

| 鍵 | 開く試験 | 内容・条件 |
|---|---|---|
| `GYOSHUKU_LARGE_ENCODER_TESTS=1` | encoder / writer 17 class の `…FullSize` 24 件 | 元の 1 / 4 / 8 / 9 / 20 / 128 MiB と全分割幅、BZip2 splice の16 MiB並列検査を保持する。CI は件数を `swift test list` から求め、全件の実行を確かめる。CI は Xcode 27 / Swift 6.4 で build した release test を macOS 27 と macOS 26 で実行する。既定の境界・復旧検査と実測は [encoder検証記録](../Documentation/verification/2026-10-07-encoder-debug-speed.md) と [BZip2検証記録](../Documentation/verification/2026-10-08-bzip2-splice-mini-ab.md) |
| `GYOSHUKU_ENCODER_TIMING=1` | ✱ `EncoderWriterOverheadProbeTests`・工程の計測 | probe は Copy / file I/O の対照を測る。`ENCODER_PHASE`、工程名、秒、入力 byte、出力 byte を TSV で出す。encoder / writer、corpus、KaitoKit、oracle、CRC、Data append を分ける。tar・LHA・7z の編集の差分試験（`test.{tar,lha,7z}-differential.*`）、ZIP の展開結果の照合（`test.zip-verify.*`）、ZIP64 の境界の試験（`test.zip64-*`）の工程も出す |
| `GYOSHUKU_FILTER_SPEED_PROBE=1` | ✱ `FilterSpeedProbeTests` | Delta（距離1・4・256）、LHA CRC-16、LZW16、LH5 bit結合を最適化前の参照と局所比較する。4 MiB入力（LZWは1 MiB）、3回の最良MB/s。`-c release -Xswiftc -enable-testing --filter FilterSpeedProbeTests` |
| `GYOSHUKU_ZIP_AES_BENCHMARK=1` | ✱ `ZipAESWritingBenchmarkTests` | 2,000個の64 byte AES項目（Deflate / Stored）、512 MiBのStored AES項目、512 MiBのStored ZipCrypto項目を12 workerで各3回書く。書庫の入出力を含まないCTRとHMACだけの1 GiBも測る。入力準備とSHA-256は計測外。`-c release -Xswiftc -enable-testing --filter ZipAESWritingBenchmarkTests`。`GYOSHUKU_ZIP_AES_BENCHMARK_RUN`で出力directoryとTSVのlabelを指定する。 |
| `GYOSHUKU_ENCODER_BENCHMARK_RUN=<label>` | skip しない。計測 process の分離 | 出力を `.build/verification/encoder-speed/<label>/` に置く。before / after の反復で一時 file を共有しない |
| `GYOSHUKU_MULTICORE_BENCHMARK=1` | ✱ `ZipConcatenatedZstdProbeTests`・`MulticoreWriterTests.testNearLimitEntryWindowBoundsAfterEveryAddition` | ZIP Zstandard の連結 frame の大きさと独立した reader での読取り、16 MiB直前の項目を並べた時のpending上界。大入力はreleaseで実行。frame の大きさの比較は、`GYOSHUKU_MULTICORE_CORPUS=<dir>` と、その隣の `results.jsonl`（0.21.0 まであった `MulticoreBenchmarkTests` の計測結果）も必要。writer 全経路の速さは `Benchmarks/multicore.py` で測る |
| `GYOSHUKU_LZ4_BENCHMARK=1` | ✱ `LZ4FrameEncoderBenchmarkTests` | LZ4 frame の 16 MiB text / random、block checksum 付き・単一 worker、5回の最良値と中央値。`…_REPEATS`、`…_CORPORA`で条件を変更できる。`-c release` 必須 |
| `GYOSHUKU_LZW_BENCHMARK=1` | ✱ `LZWStreamEncoderBenchmarkTests` | LZW codec 単体の maxbits 12 / 16、4 MiB text / `/usr/lib/dyld` / 固定 seed の 4 MiB random、5回の最良値と中央値。`…_REPEATS`で回数を変更できる。`-c release` 必須 |
| `GYOSHUKU_LH5_BENCHMARK=1` | ✱ `LH5EncoderBenchmarkTests` | LH5 codec 単体の 4 MiB text / `/usr/lib/dyld` / 固定 seed の 4 MiB random / 2 KiB の member 10,000 個（`small`）、level 1・6・9、3回の最良値と中央値。`…_REPEATS`、`…_LEVELS`、`…_CORPORA`、`small` の `…_MEMBER_BYTES`、`…_MEMBERS`で条件を変更できる。`-c release` 必須 |
| `GYOSHUKU_BZIP2_BENCHMARK=1` | ✱ `Bzip2BlockScannerBenchmarkTests` / `Bzip2EncoderBenchmarkTests` | 4 MiB text / 交互列 / run / 固定 seed random の block scanner（level 1・9、20回）と、逐次 libbz2 と全 byte を照合する圧縮全体（3回）の最良値と中央値。`…_REPEATS`で回数を変更できる。`-c release` 必須 |
| `GYOSHUKU_LZMA_BENCHMARK=1` | ✱ `LZMAEncoderBenchmarkTests` | 自前 LZMA2 / xz / Apple の level 1・6・9、4 MiB text と実在 Mach-O（最大 32 MiB）。`-c release` 必須。design.md の自前 LZMA encoder 節 |
| `GYOSHUKU_LZMA_FINDER_PROBE=1` | ✱ `LZMAMatchFinderProbeTests` | 全位置 `record:true` のfinderとraw LZMA1の時間比f。level 6、4 MiB text / Mach-O実行file / 固定seedの16 MiB random、任意の `GYOSHUKU_LZMA_FINDER_PROBE_FILE`。`-c release` 必須。`…_LEVELS=4,6,9` / `…_REPEATS`（既定3）で条件指定、`…_MAX_BYTES`は短い起動確認専用。各corpus / levelをtag + JSONの一行で報告。design.md参照 |
| `GYOSHUKU_LZMA_MT_BENCHMARK=1` | ✱ `LZMAMultithreadedBenchmarkTests` | raw LZMA1 level 6の逐次 / 専用finder ThreadのMB/sと秒、全sample、byte identity。4 MiB text / Mach-O試験実行file / 16 MiB random、任意の `GYOSHUKU_LZMA_MT_BENCHMARK_FILE`。`-c release` 必須、`…_REPEATS`は既定3でbest-of-3。初期化・compact・joinを含む。 |
| `GYOSHUKU_PPMD_BENCHMARK=1` | ✱ `PPMdEncoderBenchmarkTests` | var.H / var.I と 7zz single-thread、level 1・6・9、8 MiB 英文風 text と実在 Mach-O（最大 16 MiB）。order / restart を指定し 7zz の実 heap も記録する best-of-5 の TSV。`-c release` 必須。design.md の PPMd 節 |
| `GYOSHUKU_ZSTD_BENCHMARK=1`（任意で `GYOSHUKU_ZSTD_ALL_LEVELS=1`） | ✱ `ZstdEncoderBenchmarkTests` | 4 MiB text / 実在Mach-O（最大32 MiB）/ 固定seedの16 MiB tar風混合入力、level 1・3・9・19（または全19 level）、最低5回の最良値、必須zstd / KaitoKit復号。1〜4 KiB の独立 frame 10,000 個を level 3・9・19 で続けて作る計測（ZSTD-SMALL）も走る。`-c release` 必須 |
| `GYOSHUKU_ZSTD_PARALLEL_BENCHMARK=1` | ✱ `ZstdParallelBenchmarkTests` | 上のtext / Mach-O連結を繰り返した256 MiB、公開 `.zst` / `tar.zst` writerを1 / 4 / 8 / 12 threadで最低5回、file I/Oを含む。thread間byte一致と必須zstd検査 |
| `GYOSHUKU_LARGE_ZIP_TESTS=1` | `ZipReencryptionBoundaryTests` の `testLarge…` 3 件 | 300 MiB の payload と、ZIP32 の上限（4 GiB）をまたぐ再暗号化。10 GiB 以上の空き |
| `GYOSHUKU_LARGE_TAR_TESTS=1` | `CompressedTarWriterTests.testEntryLargerThanFourGiB…` | 4 GiB を越える entry。6 GiB 以上の空き |
| `GYOSHUKU_LARGE_TESTS=1` | `CompressedTarLargeOffsetTests` | 4 GiB を越える CRC の結合と image の offset |
| `GYOSHUKU_TAR_LARGE=1`・`GYOSHUKU_LHA_LARGE=1`・`GYOSHUKU_7Z_LARGE=1` | `TarUpdaterLargeMemberTests`・`LHAUpdaterLargeOffsetTests`・`SevenZipUpdaterLargeOffsetTests` | sparse file で 4 GiB（tar は 9 GiB の member）を越える offset の編集 |
| `GYOSHUKU_TAR_ORACLE_DIR=<dir>` | `TarUpdaterOracleTests` | `<dir>/arc/*.tar` の編集を `<dir>/out/*.intended.tar` と byte 比較 |
| `GYOSHUKU_TAR_GIT_REPO=<clone>` | `TarUpdaterInteropTests.testRealGitArchiveCommentIsPreserved` | 9fb6ee2 を含む GyoshukuKit の clone から `git archive` した tar |
| `GYOSHUKU_P2_COMPAT_OUTPUT=<dir>`（任意で `GYOSHUKU_P2_COMPAT_BASELINE=<dir>`） | `WriterOutputBaselineTests` | 全形式の出力を書き出し、別の build が書いた同名の file と byte 比較 |
| `GYOSHUKU_SCALE_PROBES=1` と `GYOSHUKU_SCALE_CORPUS=<dir>`（任意で `GYOSHUKU_SCALE_NEW_ARCHIVES=<dir>`） | ✱ `CompressedTarScaleProbeTests.testMixedNewAndOldLayouts` | `<dir>/arc/mixed.{tar,tgz,tbz,txz}` の新旧の配置の編集（TAR-SCALE） |
| `GYOSHUKU_SCALE_PROBES=1` | ✱ `EditPathReservationScaleProbeTests` | 1,000〜4,000 entry の一括改名（EDIT-RESERVATION-SCALE） |
| `GYOSHUKU_SCALE_PROBES=1`（任意で `GYOSHUKU_CAPABILITY_SCALE_{CASES,ENTRIES,STAGES}`＝comma 区切り、`…_REPEATS`、`…_DIR`） | ✱ `CapabilityScaleProbeTests` | 20,000・180,000 項目の 7z・tar・LHA（ASCII・日本語・NFD の名前、7z の solid）で、編集できるかの判定を工程ごとに測る（CAPABILITY-SCALE、memory は CAPABILITY-SCALE-MEMORY）。時間の閾値は無い。`…_DIR` に書庫を残すと二つの build を同じ入力で比べられる |
| `GYOSHUKU_P14_ARCHIVES=<dir>`（任意で `GYOSHUKU_P14_ASSERT=1`） | ✱ `CompressedTarScaleProbeTests.testXZPackingArchives` | `<dir>/{mixed,payload,mid}.tar.xz`（あれば `old-*` も）の編集（TAR-XZ-PACKING） |
| `GYOSHUKU_ZIP_SCALE_ENTRIES=<n ≥ 2>`・`GYOSHUKU_TAR_SCALE_ENTRIES=<n ≥ 3>`・`GYOSHUKU_LHA_SCALE_ENTRIES=<n ≥ 3>` | ✱ `ZipUpdaterScaleProbeTests`・`TarUpdaterScaleProbeTests`・`LHAUpdaterScaleProbeTests` | n entry の書庫の編集（ZIP-/TAR-/LHA-SCALE）。LHA の閾値は n = 100000 のときだけ |
| `GYOSHUKU_ZIP_APPEND_ENTRIES=<n ≥ 2>` | ✱ `ZipRecordLengthTests.testAppendScaleProbe` | n 項目の ZIP に同じ数の小さい項目を足す編集と、先頭を消して詰める編集（ZIP-APPEND、出力の SHA-256 つき） |
| `GYOSHUKU_TAR_APPEND_ENTRIES=<n ≥ 1>` | ✱ `TarUpdaterScaleProbeTests.testSmallMemberAppendTimingsAndWriteCalls` | 1 KiB の file を n 個、一括（通知なし・あり）・一件ずつ・folder ごとに追加する時間と、64 MiB + 1 byte の file 四つを一括追加する時間、書込みの回数・量（TAR-APPEND、TAR-APPEND-IO）。約 550 MiB の空き |
| `GYOSHUKU_TAR_RENAME_ALL_ENTRIES=<n ≥ 2>`（任意で `GYOSHUKU_TAR_HEADER_CACHE_BYTES=<byte>`） | ✱ `TarEditPlanTests.testRenameAllCommitTimingsAndSourceReads` | n member を全て改名する編集と、先頭を消して詰める編集の時間と原本の読取量を、clone 出力と逐次出力で測る（TAR-RENAME-ALL、TAR-RENAME-ALL-IO） |
| `GYOSHUKU_RELOCATED_APPEND_MIB=<n ≥ 1>`（任意で `…_ROUNDS`、既定 3） | ✱ `SegmentedRelocationTests.testLargeRelocatedAppendCommitTimings` | n MiB を追加した後に位置の変わる削除・改名をする tar / 7z の commit（RELOCATED-APPEND）。約 4 × n MiB の空き |
| `GYOSHUKU_TAR_FULL_ENCODE_MIB=<n ≥ 4>`（任意で `…_REPEATS`、既定 3） | ✱ `CompressedTarScaleProbeTests.testFullEncodeWithoutReusableChunks` | 運べる chunk の無い tar.gz / tar.bz2 の一件の改名と、同じ片を一度だけ符号化した時間（TAR-FULL-ENCODE） |
| `GYOSHUKU_SELF_CHECK_SHARE_PROBE=1`（任意で `…_REPEATS`、既定 3） | ✱ `SelfCheckShareProbeTests` | 追加した範囲の自己検査が、LHA と 7z LZMA2 の追加・commit に占める割合（SELF-CHECK-SHARE）。`…_MIB` は短い起動確認専用。`GYOSHUKU_MULTICORE_CORPUS` があれば入力に加える。`-c release` 必須 |
| `GYOSHUKU_LHA_STORED_CRC_PROBE=1`（任意で `…_REPEATS`、既定 5） | ✱ `LHAStoredCRCShareProbeTests` | 無圧縮の LHA の書込みに CRC-16 が占める割合（LHA-STORED-CRC）。`…_MIB` は短い起動確認専用。`-c release` 必須 |
| `GYOSHUKU_7Z_SCALE_DIR=<dir>`（任意で `GYOSHUKU_7Z_SCALE_CASE=<fixture>/<操作>`） | ✱ `SevenZipUpdaterScaleProbeTests` | `<dir>/{g_real,g_k100,z_k100,z_real_default}.7z` の編集（7Z-SCALE） |
| `GYOSHUKU_LIVE_NAME_SCALE=1` | ✱ `LiveNameCheckTests.testShiftJISFirstScanWhenEnabled` | 500,000 個の Shift-JIS の名前の検査（LIVE-NAME-SCALE） |
| `GYOSHUKU_SCALE_ASSERT=1` | ✱ すべて | 時間の閾値の超過を失敗にする。無ければ行（と `*-MISS` の行）を出すだけ |
| `GYOSHUKU_{TAR,LHA,7Z}_DIFF_ITERATIONS=<n>` | `*UpdaterDifferentialTests`（skip しない） | 反復の回数。既定は 300・300・200 |
| `GYOSHUKU_P3_REPETITIVE_FIXTURE=1` | `CompressedTarTestSupport.fixture`（skip しない） | large-A / large-B の先頭 64 KiB を乱数にせず、同じ byte のままにする |

## 検証出力の保存

`TestSupport.directory(label)` は `.build/verification/<label>` を空にして作り、試験の後も残す。失敗したときに
書庫と外部ツールの log を調べるためで、同じ label の次の実行が消す。数十 MiB を超える出力はその試験が成功後に消す。
label は suite の中で重ねない（重なると別の試験の出力を消す）。

`ZipPPMdWriterTests` / `SevenZipPPMdWriterTests` は level 1・既定6・9と order / memory の上書き、
ZIP AES / ZipCrypto、7z AES / header 暗号化・solid・BCJ / ARM64 / Delta、updater / rewriter を検査する。
必須の7zz `t / l -slt / x` と KaitoKit の全 byte 往復、7zz が書く PPMd の逆方向、
既定は 256 KiB + 17 byte text と1 MiBモデルの restart、thread 数による出力 byte 一致を扱う。
元の20 MiBは `…FullSize` に残す。encoder 単体は同じ text と256 KiBの全256値乱数（各byteを二度置く）を1 MiBモデルで圧縮し、
H / I restart と I cut-off を count > 0、7z / ZIP oracleとKaitoKitの全byte復号で確認する。
ZIP の7zz一覧は `PPMd` のみのため parameter word を直接検査し、7z は表示の order / memory と5 byte propertiesを照合する。

## 外部ツールが無いとき

- 方針は一つ: 参照ツールが無ければ失敗する（skip しない）。`ReferenceTool.run` と `ReferenceTool.require(候補)`、それを使う
  `TestSupport.run`・各 `*TestSupport` の `run` / `verify`・`SevenZipExternalOracles.check` は XCTFail して throw する。
- skip するのは名前に `WhenAvailable` を含む試験（`ReferenceTool.optional(候補)`。現状は `ArchiveRewriterTests.testLHAOutputPassesLhasaWhenAvailable`、
  `LHAEntryNameSplitTests` の `testLhasaListsTheSamePathsWhenAvailable` と `testLHaForUNIXListsTheSamePathsWhenAvailable`）と、
  ツールではなく環境の機能が無いとき（`ArchiveTestDisk` の hdiutil image、APFS clone、sparse file）だけ。
  `ReferenceToolPolicyTests` が両方の経路を固定する。
- 7zz や GNU tar があるときだけ照合を足す: `LHAUpdaterLargeOffsetTests`・`SevenZipUpdaterLargeOffsetTests`・
  `TarUpdaterInteropTests`・`SevenZipUpdaterDifferentialTests`。`XZPackingLayoutTests` は xz が無ければ失敗する。
- CI は必須ツールの導入を `.github/actions/install-oracles` にまとめ、`command -v` で確認し、不足時は hosted だけで `brew install sevenzip zstd xz lzip lz4 brotli lhasa gnu-tar autoconf automake` する。自前では不足を失敗にする。
  固定commitの LHa for UNIX は、hosted では job ごとに、自前では runner と commit ごとに一度ビルドして使い回す（`.github/ci/lha-unix.sh`）。製品の依存には加えない。
  `build-and-test` の2 shard は push・同一 repo の PR・定時・手動では自前の `[self-hosted, shunnag-arm64]`、fork PR では hosted の `xcode-27` を使う（[CI の運用](../Documentation/testing.md#toolchain-と-ci)）。
  build は Xcode 27 / Swift 6.4 のみ。macOS 27 では既定の debug suite と、release の
  `GYOSHUKU_LARGE_ENCODER_TESTS=1` / `--filter FullSize` による大入力の試験を実行する。
  macOS 26 向けの `build-for-macos-26` は全 event で hosted の `xcode-27` を使い、hosted の `macos-26-runtime` と絶対 checkout path を揃える。
  そこで build した test bundle・resource・依存 dylib と FullSize の識別子を macOS 26 に運び、
  コンパイルせず artifact に同梱した Xcode 27 の xctest runner と framework / dylib で同じ試験を行う。
  Xcode 26 の system xctest は XCTestCore の interop symbol が不足し、Xcode 27 の test bundle を load できない。
  製品コードは macOS 26 の OS Swift runtime 上で動かし、OS の差を検査する。
  実際の test failure と実行件数0は失敗にする。Swift 6.3.3 の `-O` による `TaskLocal<function?>` の
  誤コンパイル（2026-10-08 確認）のため、Xcode 26 / Swift 6.3 での build はサポートしない。

`LHACompressionMethodTests` は Lhasa・7zz に加えて `~/.local/bin/lha-unix`（LHa for UNIX）を必須にする。
`--help` の `o[567]` を確認して `-ao62` / `-ao72` で逆方向の書庫も作る。未導入なら失敗する。
空 LHA の `[0]` を認識しないツールは同じ byte の基準書庫と終了値を比較する。
CP932 の日本語名は raw header と KaitoKit、文字コードを指定した LHa for UNIX の `-t` で検証する。
macOS の Lhasa / 7zz は日本語名での抽出を復元できないため、全 member の `t` と ASCII member の抽出を照合する。

`CompressedTarNewFormatTests` は tar.lzma / tar.lz / tar.lz4 / tar.br / tar.Z を実ツールで復号し、
bsdtar の stdin に pipe して一覧・抽出を検査する。20 MiB の混合入力、lzip level 0 / 6 / 9 と
trailer から数えた複数 member、KaitoKit の全 byte 往復も検査する。`ArchiveRewriterNewTarFormatTests` は
ZIP との相互変換と tar.lz4 / tar.lz の削除・改名・追加を扱う。
`SingleStreamCompressorTests` は既定で9形式の空・1 byte・128 KiB text・1 MiB + 17 byte乱数の実ツールとKaitoKit往復、
乱数のbzip2 level 9で二つのblockの入力順、読取 byte 進捗、directory / symlink / 既存出力の拒否、
公開時の競合、途中取消しの一時file削除を検査する。
`LzipCompressorTests` はメモリ予算による並列数制限、辞書を保った拒否、DSの分数、
16 MiB境界を越える入力の逐次・並列byte一致とpending input上界を検査する。
`/opt/homebrew/bin/lzip`・`lz4`・`brotli`、xz、macOS の gzip / bzip2 / uncompress と bsdtar を必須にする。
`CompressedTarZstdTests` は level 1 / 3 / 19、20 MiB入力と4 threadの複数frame、
`zstd -t` と decoderからbsdtarへのpipe、KaitoKit往復、ArchiveRewriterの追加・削除・改名を検査する。
単独 .zstも `SingleStreamCompressorTests` の既定ケースと、1 MiB text・9 MiB乱数の `…FullSize` に含める。
`ZipZstdWriterTests` は必須7zzの `i / t / l -slt / x` とKaitoKitで非暗号・AES・ZipCryptoを照合し、
raw entry dataのzstd復号、単一frame・ZIP64・updater追加・rewriterも検査する。
7-Zip 26.03はmethod 93の実抽出に成功する。必須の `/opt/homebrew/bin/zstd` はCIでも導入する。
空 .Z を BSD uncompress が拒否する既知の制限は終了値・診断・空出力を照合し、KaitoKit と7zzで復号する。
制限付き環境が `uncompress -c` の `/dev/stdout` 再openだけを拒否した場合は同じ実ツールのfile出力を使う。


### 速さ優先の圧縮率 probe

`GYOSHUKU_SPEED_RATIO_CORPUS=<directory>` で `SpeedPriorityRatioProbeTests` を有効にする。
`hdr32.txt` / `bin32` / `mixed32.bin` を、Apple XZ・自前XZ level 6・lzip level 6・
ZIP Zstandard level 3・7z solid LZMA2（Apple / level 6）の既定と速さ優先で比較する。
7z solidは同じ入力を四つの8 MiB memberへ分ける。出力byteと増加率を標準エラーへ表示し、
`.build/verification/speed-priority-ratio/sizes.json` に保存する。

既定byteの基点は `Tests/Fixtures/speed-priority` の3b74afb fixtureで、通常試験でも照合する。
`GYOSHUKU_SPEED_RECORD_BASELINE` は基点での初回採取専用。変更後のwriterから再生成しない。

`GYOSHUKU_SPEED_RATIO_VERIFY=1` と同じcorpusを指定すると、`testSavedProbeRoundTrips` が
保存済みの出力を再圧縮せずKaitoKitとxz / lzip / 7zz / zstdで検査する。

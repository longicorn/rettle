# アーキテクチャ決定記録 (ADR) - Rettle ロガーサブシステム

[English](adr.md)

* **ステータス**: 承認済み (Accepted)
* **日付**: 2026-11-21 (改訂: 2026-11-30)
* **決定者**: Rettle 開発チーム
* **関連ドキュメント**: [要求仕様書 (PRD)](prd.ja.md), [全体アーキテクチャ ADR (`docs/adr.ja.md`)](../adr.ja.md), [タスクサブシステム ADR (`docs/task/adr.ja.md`)](../task/adr.ja.md), [ネットワークサブシステム ADR (`docs/network/adr.ja.md`)](../network/adr.ja.md), [メッセージサブシステム ADR (`docs/message/adr.ja.md`)](../message/adr.ja.md)

---

## 1. 背景と課題

Rettle は、独立したスレッド上でストリーミングデータパイプラインを協調動作させる Ruby 製の軽量並行 ETL フレームワークです。宣言的 DSL (`Rettle.new`)、事前 DAG 解決、タスクワーカープール（`workers: N`）による水平スケーリング、および透過的メッセージラッピング（`Rettle::Message`）の導入に伴い、パイプライン実行における運用可観測性の確保が極めて重要となっています。

これまで、実行時の診断、タスクの監視、および捕捉されなかった例外の出力には、アドホックな標準出力（`puts`, `p`）が使用されていました。これにより、運用上以下の課題が生じていました：
1. **一元管理基盤との統合の欠如**: Rails のバッチ実行基盤（ActiveJob や Solid Queue など）をはじめとする現代的な Ruby アプリケーションでは、一元的なログ基盤（`Rails.logger`, Syslog, Logstash, Datadog など）に依存しています。ハードコードされた標準出力は、ホストアプリケーションによる収集、ルーティング、制御（抑制）が困難でした。
2. **マルチワーカー並行処理コンテキストの欠如**: 各タスクはスレッド上で並行実行され、ワーカープール（`workers: N`）が設定されたタスクでは同一論理ステージに対して複数の競合コンシューマスレッドが動作します。コンテキストの付与されていないログメッセージではタスク識別子やワーカープールのインデックスが欠落し、競合状態の診断、アイテムフローの追跡、あるいは特定ワーカーの障害原因の特定が不可能でした。
3. **ログレベル制御の不能**: フレームワークのソースコードを変更しない限り、本番環境で診断出力を抑制したり、デバッグモードで詳細化したりすることができませんでした。
4. **タスク分離違反のリスク**: ロギング機構によって、タスクブロックが外側のパイプラインインスタンスや外部の実行状態を不用意に参照・捕捉してしまう事態は避けなければなりません。

Rettle には、フレームワーク内部の診断を標準化し、タスク実装者にとって直感的な API を提供する、スレッドセーフでワーカー対応、かつフレームワーク非依存の正式なロギングサブシステムが必要です。

---

## 2. 決定要因

* **外部依存ゼロ**: gem の依存（ActiveSupport など）を追加せず、Ruby 標準ライブラリ（`logger`）のみで動作すること。
* **フレームワーク非依存と相互運用性**: 単体の Ruby スクリプトでそのまま動作しつつ、ホストアプリケーションの `Rails.logger` などともスムーズに統合できること。
* **直感的なタスク記述体験とタスク分離**: タスク定義内から `task.logger` を使い、外側のパイプラインを参照せずにログ出力できること。外部状態の管理は作成者の責任です。
* **ワーカー対応のコンテキスト可観測性**: タスクから出力されるログ行には、並行スレッドおよび競合コンシューマプール間でのログ解析を容易にするため、タスクのメタデータ（`type` と `name`）およびワーカーインデックス（`worker_index`）が自動的に付与されること。
* **メッセージメタデータの可観測性**: 生のペイロードと併せて `Rettle::Message` の属性（`data.from`, `data.hops` など）を直接かつ自然にログ出力できること。
* **スレッドセーフ性と性能**: 複数ワーカーが並行稼働する高負荷環境下でもログ出力の破壊やメモリリークを起こさず、パイプラインのスループットを低下させないこと。

---

## 3. 検討した選択肢

* **選択肢 1: `ActiveSupport::TaggedLogging` を必須要件とする**
  * *メリット*: Rails エコシステムにおける標準的なタギング機構を利用可能。
  * *デメリット*: ActiveSupport へのハード依存が発生し、Rettle の「外部依存ゼロ」の基本原則に反する。
* **選択肢 2: スレッドローカルストレージによる動的タグ付け (`Thread.current[:rettle_worker_context]`)**
  * *メリット*: タスクブロックへのコンテキストラッパー受け渡しを回避できる。
  * *デメリット*: Fiber やスレッドスケジューラ間で挙動が壊れやすく、Solid Queue などの常駐スレッドプールにおいてスレッドローカル状態の汚染・漏洩リスクがある。また、ログ呼び出し毎に動的なハッシュ探索コストが発生する。
* **選択肢 3: デュアルインターフェースを備えたワーカー別コンテキストプロキシラッパー (`TaskLoggerProxy`)**
  * *メリット*: gem 依存ゼロ、自動コンテキストタグ付け（`[Rettle][<type>:<name>#<worker_index>]`）、簡潔なショートハンド（`task.logger("msg")`）とメソッドチェーン（`task.logger.info("msg")`）の両方をサポート、スレッドセーフ、ワーカー初期化時に不変プレフィックス文字列を事前生成、スレッドローカルを汚染せず標準 `Logger` 互換インスタンスに透過的に委譲。
  * *デメリット*: ワーカーコンテキストごとに軽量なプロキシオブジェクトが生成される。

---

## 4. 決定内容

採用された選択肢: **選択肢 3: デュアルインターフェースを備えたワーカー別コンテキストプロキシラッパー (`TaskLoggerProxy`)**。

### 4.1 設定階層と解決ロジック

ロガーの設定は、3 段階の階層構造で解決されます：
1. **インスタンスレベルでのオーバーライド**: `pipeline.run(logger: custom_logger)` で指定されたロガー。
2. **グローバルデフォルト**: トップレベルモジュールで `Rettle.logger = custom_logger` として設定されたロガー。
3. **フォールバックデフォルト**: `$stdout` に `Logger::INFO` で出力する、遅延初期化された Ruby 標準の `Logger`。

```ruby
module Rettle
  class << self
    attr_accessor :logger

    def default_logger
      @default_logger ||= Logger.new($stdout).tap do |l|
        l.level = Logger::INFO
      end
    end
  end
end
```

パイプラインインスタンス内部（`Rettle#initialize`）では、次のようにロガーを決定します：
```ruby
@logger = options[:logger] || Rettle.logger || Rettle.default_logger
```

### 4.2 デュアルモードのタスクロギングインターフェース (`Task#logger`)

タスク定義ブロック内において、`task.logger` は直接呼び出しのショートハンドと、標準的なログレベル指定のメソッドチェーンの両方をサポートします：

1. **ショートハンド呼び出し**:
   ```ruby
   task.logger("レコードチャンクを処理中", level: :info)
   # レベルを省略した場合はデフォルトで :info となります:
   task.logger("リモートレコードを取得中")
   ```
2. **メソッドチェーン呼び出し**:
   ```ruby
   task.logger.debug("1024バイトのペイロードを受信")
   task.logger.info("500件のアイテムを処理完了")
   task.logger.warn("ネットワーク再試行を実行")
   task.logger.error("レコード id=42 の処理に失敗")
   task.logger.fatal("復旧不能な致命的エラー")
   ```

### 4.3 ワーカーコンテキストタグ付けと `TaskLoggerProxy` 実装アーキテクチャ

並行タスクやワーカープール（`workers: N`）間での明確な可観測性を提供するため、`TaskLoggerProxy` はワーカー実行コンテキストの初期化時に不変プレフィックス文字列を事前組み立てします：
* **単一ワーカタスク** (`workers: 1` または `worker_index: nil`):
  `[Rettle][<type>:<name>]`
* **複数ワーカータスクプール** (`workers: N`, `worker_index: 0..N-1`):
  `[Rettle][<type>:<name>#<worker_index>]`

```ruby
class TaskLoggerProxy
  LEVELS = %i[debug info warn error fatal unknown].freeze

  attr_reader :target_logger, :prefix

  def initialize(target_logger, type:, name:, worker_index: nil)
    @target_logger = target_logger
    @prefix = if worker_index
                "[Rettle][#{type}:#{name}##{worker_index}]"
              else
                "[Rettle][#{type}:#{name}]"
              end.freeze
  end

  LEVELS.each do |level|
    define_method(level) do |progname_or_msg = nil, &block|
      if block
        @target_logger.public_send(level) { "#{@prefix} #{block.call}" }
      elsif progname_or_msg
        @target_logger.public_send(level) { "#{@prefix} #{progname_or_msg}" }
      end
    end
  end

  def level
    @target_logger.level
  end

  def level=(val)
    @target_logger.level = val
  end
end
```

タスクワーカー実行コンテキスト内部での利用：
```ruby
class Task
  def logger(message = nil, level: :info, &block)
    @logger_proxy ||= TaskLoggerProxy.new(
      pipeline.logger,
      type: @type,
      name: @name,
      worker_index: @worker_index
    )

    if message || block
      @logger_proxy.public_send(level, message, &block)
    else
      @logger_proxy
    end
  end
end
```

### 4.4 `Rettle::Message` との連携とタスク分離

タスクブロックは、外側のパイプラインを参照せずに `task` を通じてログを出力できます：
* `Rettle::Message` でラップされたメッセージを受信する際、実装者はログ内でメッセージの出所を直接参照できます：
  ```ruby
  etl.task :transform, 'enrich', workers: 2, to: 'sink' do |task|
    task.each_recv do |data|
      task.logger.info("Processed item #{data[:id]} from #{data.from} (lineage: #{data.hops.join('->')})")
      task.send(data)
    end
  end
  ```
* 出力例：
  ```text
  I, [2026-11-21T16:30:00.000000 #12345]  INFO -- : [Rettle][extract:source_api] Fetching raw items from upstream API...
  I, [2026-11-21T16:30:00.005000 #12345]  INFO -- : [Rettle][transform:enrich#0] Processed item 101 from source_api (lineage: source_api)
  I, [2026-11-21T16:30:00.008000 #12345]  INFO -- : [Rettle][transform:enrich#1] Processed item 102 from source_api (lineage: source_api)
  I, [2026-11-21T16:30:05.012000 #12345]  INFO -- : [Rettle][load:sink] Persisted item 101
  ```

### 4.5 並行処理とスレッドセーフ性

* **I/O 同期**: Ruby 標準の `Logger` は、内部の Mutex インスタンスを使用してログデバイスへの書き込みを同期します。基底のロガーへ直接委譲することでスレッドセーフ性が担保されます。
* **ステートレスな委譲**: `TaskLoggerProxy` は対象ロガーと事前生成された不変プレフィックス文字列の参照のみを保持します。同一チャネルから受信する複数の並行ワーカーも、共有可変状態を持つことなく独立して実行されます。
* **スレッドローカル非汚染**: ワーカーコンテキストは、タスクブロックに渡された `Task` / ワーカーインスタンスに明示的に紐付けられます。常駐スレッド環境（Solid Queue など）においても Fiber やスレッドローカルの汚染や漏洩が起きません。

### 4.6 フレームワーク内部診断の刷新

Rettle コア内の既存の `puts` および `p` はすべて構造化されたロガー呼び出しに置き換えます：
* **`DEBUG`**: 事前 DAG トポロジー検証、チャネルバッファ割り当て、タスクワーカースレッドの起動 (`Spawning worker #0 for transform:enrich`)、個別チャネルの EOF 追跡。
* **`INFO`**: パイプライン実行開始、ワーカープール配備確認、調整済みパイプライン EOF 完了通知、パイプライン実行完了サマリー。
* **`WARN`**: Watchdog による異常終了通知（同報スレッドへの停止通達）。
* **`ERROR`**: タスクワーカースレッドで捕捉されなかった例外（ワーカー識別子、例外クラス、メッセージ、バックトレースを含む）：
  ```ruby
  logger.error("Task failed: #{e.class}: #{e.message}\n#{e.backtrace&.join("\n")}")
  ```

---

## 5. 結果とトレードオフ

### メリット
* **スムーズな Rails 統合**: `Rettle.logger = Rails.logger` を設定するだけで、フレームワークおよびタスクのすべてのログが標準の Rails ログ出力先にルーティングされます。
* **一元的な可観測性**: 並行タスクおよびワーカープールが出力する全ログにタスク名とワーカーインデックス（`[Rettle][<type>:<name>#<worker_index>]`）が自動付与され、マルチスレッド環境でのトレース出力が明確になります。
* **依存関係のオーバーヘッドゼロ**: 外部 gem を一切追加せず、Ruby 標準ライブラリのみで完結します。
* **遅延評価のサポート**: ブロック渡し（`task.logger.debug { 重いインスペクション }`）に対応し、デバッグログが無効な場合の文字列生成コストを回避できます。
* **事前生成プレフィックスによる高効率**: ワーカー初期化時に `@prefix` を一度だけ組み立てるため、高頻度のログ出力時にも文字列補間オーバーヘッドが発生しません。

### 考慮点 / トレードオフ
* **プロキシインスタンスの生成**: タスクワーカーごとに 1 つの `TaskLoggerProxy` インスタンスを生成します。パイプライン実行中にワーカーは常駐するため、メモリオーバーヘッドは極めて軽微です。
* **ロガーのダックタイピング**: カスタムロガーを渡す場合、Ruby 標準の `Logger` インターフェース（`debug`, `info`, `warn`, `error`, `fatal`）に準拠している必要があります。非標準なロガーの場合は軽量なアダプターが必要になる場合があります。

---

## 6. 関連ドキュメント

* **要求仕様書 (PRD)**: [docs/logger/prd.ja.md](prd.ja.md)
* **全体アーキテクチャ ADR**: [docs/adr.ja.md](../adr.ja.md) (ADR-005, ADR-006, ADR-007)
* **タスクサブシステム ADR**: [docs/task/adr.ja.md](../task/adr.ja.md)
* **ネットワークサブシステム ADR**: [docs/network/adr.ja.md](../network/adr.ja.md)
* **メッセージサブシステム ADR**: [docs/message/adr.ja.md](../message/adr.ja.md)

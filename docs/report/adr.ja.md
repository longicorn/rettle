# アーキテクチャ決定記録 (ADR) - Rettle Report サブシステム

[English](adr.md)

* **ステータス**: 承認済み (Accepted)
* **日付**: 2026-11-21 (更新: 2026-11-30)
* **決定者**: Rettle Engineering
* **関連ドキュメント**: [要求仕様書 (PRD)](prd.ja.md), [フレームワーク ADR (`docs/adr.md`)](../adr.ja.md), [Task ADR (`docs/task/adr.md`)](../task/adr.ja.md), [Network ADR (`docs/network/adr.md`)](../network/adr.ja.md), [Message ADR (`docs/message/adr.md`)](../message/adr.ja.md), [Logger ADR (`docs/logger/adr.md`)](../logger/adr.ja.md)

---

## 1. 背景と課題 (Context and Problem Statement)

Rettle は堅牢なバッチデータ処理を支える Ruby の並行マルチスレッド ETL フレームワークです。宣言的パイプライン定義（`Rettle.new`）、事前 DAG トポロジ解決、タスクワーカープール（`workers: N`）による水平スケール並行処理、透過的メッセージラッピング（`Rettle::Message`）の導入に伴い、運用の可視化、実行出所（Provenance）の管理、および構造化された監査性の確保が極めて重要な要件となっています。

本番環境（ActiveJob や Solid Queue などを利用した Rails アプリケーションなど）において、エンジニアリングチームには構造化された実行エビデンス、運用メトリクス、監査証跡が不可欠です。従来、実行状況の可視化は以下に限定されていました：
1. `Rettle.logger` による高頻度なテキストログ出力（Logger サブシステムにて規定）。
2. メモリ上でのアドホックなタスク状態の確認。

標準ロガーはストリーミングテキストの出力に特化しており、構造化された実行履歴のクエリ、ジョブ単位のデータ出所管理、リレーショナルデータベースへの永続化には適していません。専用のレポーティング層が存在しないことには、以下の構造的課題がありました：
* **統一された実行監査の欠落**: パイプライン、構成タスク、並行ワーカープールがいつ開始・完了・失敗したか、所要時間や例外バックトレースを含む標準化された記録がない。
* **データ出所と来歴（Lineage）の喪失**: データ取得元（ダウンロード URL、ETag、ファイルサイズ、チェックサムなど）や、DAG の複数ステージにまたがる多ホップのルーティング経路を体系的に追跡する手段がない。
* **ワーカープールのメトリクス競合と集約の複雑さ**: 水平スケールされたタスク（`workers: N`）では、同一ステージに対して複数の競合コンシューマスレッドが動作します。統一された集約アーキテクチャがなければ、各ワーカーの統計情報を合算し、タスク全体の完了を判定することが極めて困難になります。
* **DB 競合とコネクションプールの枯渇リスク**: 並行する多数のタスクワーカースレッドから直接リレーショナルデータベースへ書き込むと、`ActiveRecord` との密結合を招き、コネクションプールを急速に逼迫させ、I/O レイテンシによってデータストリーミングパイプライン全体を停滞・遅延させます。

Rettle には、コア gem への外部依存ゼロを維持しつつ、タスク実行と DB 永続化を分離し、ワーカープールのメトリクスを安全に集約し、メッセージ来歴を追跡できる、アーキテクチャとして堅牢でプラガブルなレポーティングフレームワークが求められています。

---

## 2. 判断基準 (Decision Drivers)

* **コアの外部依存ゼロ (Zero Mandatory Dependencies)**: Rettle コアは `activerecord`、`activesupport`、および Rails 関連 gem を必須依存としないこと。DB 永続化の連携はダックタイピングと標準インターフェースに基づくオプトイン方式とすること。
* **プラガブルなレポーターパターン (Pluggable Reporter Pattern)**: 複数の出力先をサポートすること。未指定時は `Rettle.logger` への構造化ログ出力をデフォルトとし、設定時は ActiveRecord モデルへの永続化、さらにはユーザー独自のカスタムレポーターの注入に対応すること。
* **I/O 分離と非ブロッキング永続化 (I/O Decoupling & Non-Blocking Persistence)**: データベース書き込み処理が並行 ETL 処理スレッドを絶対に遅延・ブロックさせないこと。書き込み処理は専用のバックグラウンドワーカースレッドに委譲すること。
* **コネクションプールの最適化 (Connection Pool Optimization)**: パイプライン内のタスク数やスケールされたワーカー数（例: `workers: 32`）に関わらず、DB コネクションの取得は単一の専用ライタースレッド（`ActiveRecord::Base.connection_pool.with_connection` 内で実行）のみに限定すること。
* **タスクワーカープールの集約 (Task Worker Pool Aggregation)**: ワーカープールのライフサイクルを協調させ、全ワーカーが終了して入力チャネルがドレインされた時点で初めてタスク完了と判定すること。同時に、各ワーカーからの `task.report` メトリクスをスレッドセーフに合算し、タスク全体の要約統計として統合すること。
* **メッセージ来歴とレイテンシの追跡 (Message Lineage & Latency Tracking)**: 透過的メッセージラッパー（`Rettle::Message`）を活用し、メッセージの送信元タスク（`message.from`）、多ホップの移動履歴（`message.hops`）、およびステージ間レイテンシを監査記録できること。
* **宣言的 DSL とタスクのレポート**: タスクは接続定義を参照せずに `task.report(metrics)` を使えます。外部状態を利用する場合の安全性は作成者が管理します。
* **フェイルセーフと時間制限付きflush**: レポーターの例外は記録し、パイプラインを中断しません。flushは指定時間まで待機しますが、キュー満杯、保存失敗、タイムアウトによるイベント損失はあり得ます。

---

## 3. 検討した選択肢 (Considered Options)

* **Option 1: タスクスレッド内での同期直接書き込み**
  * *メリット*: 実装が単純であり、イベント発生と同時に記録される。
  * *デメリット*: すべてのタスクワーカースレッドが個別にコネクションプールから接続を取得するため、ワーカープール（`workers: N`）環境下で深刻な競合とプール枯渇が発生する。また DB 書き込みレイテンシが ETL 処理速度を直接低下させる。
* **Option 2: 外部イベントバス / PubSub ミドルウェアの導入 (ActiveSupport::Notifications や dry-events など)**
  * *メリット*: 高度に疎結合な Pub/Sub アーキテクチャを構築できる。
  * *デメリット*: 外部 gem や複雑な購読機構が必要となる。また同期 I/O ブロッキングを防ぐには、結局専用の永続化ワーカーが別途必要になる。
* **Option 3: 専用非同期ワーカースレッド（`Thread::Queue`）とタスクワーカー集約機構を備えた Pluggable Reporter パターン**
  * *メリット*:
    * 外部 gem なしで Ruby 標準ライブラリ（`Thread::Queue`, `Thread`）のみで完結。
    * ETL 処理およびワーカースレッドをデータベース I/O 遅延から完全に隔離。
    * 並行数やワーカー数に関わらず、ActiveRecord コネクションの消費を管理された単一スレッドのみに限定。
    * 複数ワーカーのメトリクスを安全に合算集約し、プール全体のライフサイクルを自動協調。
    * `reporter.flush` により、保留中のイベントの保存を指定時間まで待機。配信は保証しない。
    * 設定オプション（`config.report_async = true/false`）により、本番環境の非同期実行とテスト環境での確実な同期実行の両方に対応。
  * *デメリット*: スレッドのライフサイクル管理、キュー容量の上限制御、終了時のフラッシュ管理の実装が必要。

---

## 4. 決定内容 (Decision Outcome)

採用方針: **Option 3: 専用非同期ワーカースレッドとタスクワーカー集約機構を備えた Pluggable Reporter パターン**。

### 4.1 サブシステムアーキテクチャと階層

本サブシステムは主に 4 つのコンポーネントで構成されます：
1. **レポーターインターフェース (`Rettle::Reporter::Base`)**: イベント通知の規約を定義。
2. **レポーター実装**:
   * `Rettle::Reporter::LoggerReporter`: `Rettle.logger` 経由で構造化ログを出力するデフォルト実装。
   * `Rettle::Reporter::ActiveRecordReporter`: 動的スキーマリフレクションを用いて ActiveRecord モデルへ永続化する実装。
   * `Rettle::Reporter::Base` に準拠したユーザー定義のカスタムレポーター。
3. **非同期書き込みエンジン (`Rettle::Reporter::AsyncWriter`)**: インメモリキューとバックグラウンドスレッドにより非同期書き込み、バックプレッシャー、安全なフラッシュを制御。
4. **タスクワーカー集約機構 (Task Worker Metrics Aggregator)**: ワーカープールのライフサイクルを追跡し、各ワーカーの `task.report` メトリクスをスレッドセーフに統合するプロキシ。

```
+---------------------------------------------------------------------------------------+
|                                    Rettle Pipeline                                    |
|                                                                                       |
|  [Extract Task]          [Transform Task (workers: 2)]             [Load Task]        |
|    Worker #0                 Worker #0        Worker #1              Worker #0        |
|     Thread 1                  Thread 2         Thread 3               Thread 4        |
|        |                          \               /                      |            |
|        |                           v             v                       |            |
|        |                 [Task Worker Metrics Aggregator]                |            |
|        |                                  |                              |            |
|        +----------------------------------+------------------------------+            |
|                                           |                                           |
|                                           v                                           |
|                                Rettle::Reporter::Base                                 |
+-------------------------------------------+-------------------------------------------+
                                            |
                    +-----------------------+-----------------------+
                    |                                               |
                    v (デフォルト)                                   v (report_model 指定時)
+-----------------------------------+               +-----------------------------------+
|  LoggerReporter                   |               | ActiveRecordReporter              |
|  (Rettle.logger)                  |               |  +-----------------------------+  |
+-----------------------------------+               |  | Thread::Queue (イベントバッファ)|  |
                                                    |  +--------------+--------------+  |
                                                    |                 |                 |
                                                    |                 v                 |
                                                    |  +-----------------------------+  |
                                                    |  | 専用書き込みワーカースレッド    |  |
                                                    |  | (単一コネクション占有)         |  |
                                                    |  +--------------+--------------+  |
                                                    |                 |                 |
                                                    +-----------------+-----------------+
                                                                      |
                                                                      v
                                                           +--------------------+
                                                           | アプリケーション DB |
                                                           | (report_model テーブル)|
                                                           +--------------------+
```

### 4.2 専用非同期ワーカー (`AsyncWriter`) とコネクションプール保護

`report_async` が有効な場合（デフォルト: `true`）、`ActiveRecordReporter` は内部の `AsyncWriter` を通じて書き込みを実行します：

1. **キューによるバッファリング (`Thread::Queue`)**:
   * 発行されたイベント（`pipeline_start`, `task_finish` など）は正規化されたペイロード Hash に変換され、スレッドセーフな `Thread::Queue` にプッシュされます。
   * `Thread::Queue` へのプッシュは非ブロッキングであり、タスクスレッドにかかるオーバーヘッドはマイクロ秒未満です。
2. **専用のコンシューマースレッド**:
   * 単一のデーモンバックグラウンドスレッドがキューからイベントを取り出し、設定された ActiveRecord モデルへ保存します。
   * 保存処理は `ActiveRecord::Base.connection_pool.with_connection { ... }` 内で実行されるため、コネクションの占有は保存中のみに局所化され、即座に返却されます。
   * 多数の水平スケールタスク（例: 32 ワーカー）が動作する高負荷下でも、レポーティングが消費する DB コネクションは厳格に **1 つ** のみです。
3. **安全なフラッシュプロトコル (`#flush(timeout: 5)`)**:
   * `pipeline_finished` または `pipeline_failed` の発生時、パイプラインは `reporter.flush(timeout: 5)` を呼び出します。
   * フラッシュ処理は保留中のイベントを指定時間まで待機します。実行時に生成したレポーターはその後クローズし、外部から渡されたレポーターは再利用のため所有者がクローズします。
4. **キュー肥大化防止とバックプレッシャー**:
   * データベースの長時間障害時にメモリが肥大化するのを防ぐため、キューの上限件数（`max_queue_size: 1000`）を設定します。
   * 上限到達時は新しく到着したイベントを破棄し、`Rettle.logger` へ警告を出力します。
5. **同期モードへの切り替え**:
   * テストスイートやデバッグ時など、即座に DB 反映を確認したい場合は、`config.report_async = false` と設定することで同期書き込みに変更できます。

### 4.3 タスクワーカープールの可観測性とスレッドセーフなメトリクス集約

タスクワーカープール（`workers: N` または `workers: :cpu`）の導入に伴い：

1. **ライフサイクルの協調**:
   * フレームワークはタスク全体の開始を記録し、各ワーカーの初期化状況をインデックス（`worker_index`）ごとに追跡します。
   * プール内の **すべてのワーカー** が終了し、入力チャネルを完全にドレインした時点で初めてタスク完了（`#report_task_finish`）が記録されます。
2. **スレッドセーフなメトリクス集約**:
   * 各ワーカースレッドは並行して `task.report(key => val)` を呼び出します。
   * タスクプロキシは Mutex 等で保護されたスレッドセーフなアキュムレータを保持します：
     * 数値メトリクス（例: `records_processed`, `bytes_written`）は全ワーカー間でアトミックに合算され、トップレベルの集計値となります。
     * 構造化メトリクスや非数値メトリクスは、ワーカーインデックスごとに `worker_metrics: { 0 => {...}, 1 => {...} }` として保持されます。
   * タスクプール終了時、統合されたメトリクス Hash が `#report_task_finish` に引き渡されます。

### 4.4 メッセージ来歴とレイテンシの追跡アーキテクチャ

透過的メッセージラッパー（`SimpleDelegator` による `Rettle::Message`）の導入に伴い：

1. **出所メタデータの抽出**:
   * すべてのメッセージは取り込みメタデータ（`message.timestamp`）、送信元タスク識別子（`message.from`）、多ホップ移動履歴（`message.hops`）を透過的に保持します。
2. **ステージ間レイテンシの自動算出**:
   * 後続タスクはメッセージの通過時間（`transit_duration = Time.now - message.sent_at`）を自動算出できます。
   * タスクは最小・最大・平均の移動レイテンシをレポートメトリクスに記録し、パイプラインのボトルネックを特定できます。
3. **ファンイン結合時の送信元別メッセージ集計**:
   * 複数の上流タスクが単一の下流タスクへファンインする場合、下流タスクは `message.from` ごとに受信件数を自動集計（例: `sources: { task_a: 1200, task_b: 800 }`）し、複数データソース結合の監査証跡を提供できます。

### 4.5 レポーターインターフェース規約

`Rettle::Reporter::Base` は以下の標準インターフェースを定義します：

```ruby
module Rettle
  module Reporter
    class Base
      def report_pipeline_start(execution_id, context = {})
        raise NotImplementedError
      end

      def report_pipeline_finish(execution_id, status, error: nil)
        raise NotImplementedError
      end

      def report_task_start(execution_id, task_type, task_name, started_at)
        raise NotImplementedError
      end

      def report_task_finish(execution_id, task_name, status, finished_at, duration, metrics: {}, error: nil)
        raise NotImplementedError
      end

      def report_task_event(execution_id, task_name, event_data)
        raise NotImplementedError
      end

      def flush(timeout: 5)
        # 同期レポーター向けデフォルトは何もしない (no-op)
      end
    end
  end
end
```

### 4.6 使いやすいタスク API (`task.report`) とダウンローダー連携

* **タスク分離された明示的レポート**:
  ```ruby
  etl.task :extract, 'fetch_users', to: 'process_users' do |task|
    fetched_count = 1500
    task.report(records: fetched_count, source: "api_v2")
  end
  ```
  `task.report` はワーカーコンテキスト内のメトリクスを蓄積します。タスク完了時、蓄積されたデータは自動的に `#report_task_finish` にマージされます。
* **ダウンローダー出所情報の自動収集**:
  標準のダウンロード機能は以下のメタデータを自動記録します：
  * `download_url`: 対象 URI。
  * `download_etag`: HTTP ETag レスポンスヘッダ（取得可能な場合）。
  * `download_bytes`: ダウンロードしたファイルのバイトサイズ。

### 4.7 設定の解決階層

アクティブなレポーターは `Rettle#initialize` 時に以下の優先順序で解決されます：
1. `options[:reporter]`: パイプライン生成時に直接渡されたインスタンス。
2. `Rettle.configuration.reporter`: グローバルに設定されたカスタムレポーター。
3. `Rettle.configuration.report_model`: ActiveRecord モデルが設定されている場合、`Rettle::Reporter::ActiveRecordReporter.new(model, async: Rettle.configuration.report_async)` を初期化。
4. フォールバックデフォルト: `Rettle::Reporter::LoggerReporter.new(Rettle.logger)`。

```ruby
Rettle.configure do |config|
  config.report_model = BatchJobExecution
  config.report_async = true # デフォルトは true
end
```

### 4.8 柔軟なスキーマ対応（ダックタイピング）

`ActiveRecordReporter` は固定のマイグレーションを要求しません。リフレクション（`column_names` / `has_attribute?`）を用いて、モデルに存在するカラムへ動的にマッピングします：
* 標準対応カラム: `execution_id`, `task_name`, `task_type`, `status`, `started_at`, `finished_at`, `duration_seconds`, `error_message`, `error_backtrace`。
* その他の属性やカスタムメトリクスは、対象モデルに JSON/JSONB カラム（`metrics`, `payload`, `metadata` など）が存在する場合にそこへ格納されます。

### 4.9 フェイルセーフ設計

すべての永続化処理は例外ハンドリングで保護されます：
```ruby
def persist_record(attributes)
  ActiveRecord::Base.connection_pool.with_connection do
    @model.create!(attributes)
  end
rescue StandardError => e
  Rettle.logger.error("[Rettle][Report] Failed to persist report record: #{e.class}: #{e.message}")
end
```
レポーター内部のエラーはログに記録されますが、パイプラインの実行を中断・停止することはありません。

---

## 5. 影響とトレードオフ (Consequences and Trade-offs)

### メリット
* **ETL スループットの維持**: 専用非同期ワーカースレッドにより、並行データ処理タスクやワーカープールに DB I/O のレイテンシを一切与えません。
* **コネクション消費の節約**: パイプライン内の並行タスク数やワーカー数に関わらず、消費する DB コネクションは最大 1 つに抑えられます。
* **コアの外部依存ゼロ**: 純粋な Ruby 標準ライブラリのスレッドとキューのみで動作し、ActiveRecord は完全にオプショナルです。
* **ワーカープールのメトリクス統合**: 競合コンシューマワーカー（`workers: N`）間でメトリクスを自動合算しつつ、ワーカーごとの詳細内訳を保持できます。
* **エンドツーエンドの来歴と出所管理の確立**: 実行履歴、所要時間、ダウンロード出所、および `Rettle::Message` の移動レイテンシを一元的に追跡可能です。
* **テスト容易性**: `report_async = false` に設定することで、自動テスト等で同期的に即時検証できます。

### デメリット / 考慮点
* **プロセスの強制終了時のリスク**: `SIGKILL` などの捕捉不能なシグナルでプロセスが即死した場合、未書き込みのキュー内イベントが失われる可能性があります（通常終了や捕捉した例外では `#flush` によって損失を減らせますが、配信は保証されません）。
* **リフレクションのオーバーヘッド**: スキーマ属性の確認は初期化時にキャッシュし、イベント永続化時のオーバーヘッドを最小化します。

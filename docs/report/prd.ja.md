# 製品要求仕様書 (PRD) - Rettle Report サブシステム

[English](prd.md)

## 1. 概要と目的

### 1.1 概要
Report サブシステムは、Rettle パイプラインのための構造化されたプラガブルなレポートおよび監査（Auditability）フレームワークを提供します。Reporter パターンに基づき、ライフサイクルイベント、処理マイルストーン、実行証跡（Provenance）、タスクワーカープール（`workers: N`）のメトリクス集約、およびメッセージリネージ追跡を収集し、外部データベース（Rails 環境における ActiveRecord など）への永続化、または `Rettle::Logger` を通じた構造化ログ出力（フォールバック）を行います。

### 1.2 目的と背景
Rails アプリケーション内の自動バッチ処理基盤（ActiveJob や Solid Queue ワークフローなど）では、データパイプラインの正確な実行証跡と履歴の追跡が極めて重要です。専用のレポーティングサブシステムがなければ、以下を一元的に観測・記録する標準機能がありません：
* パイプライン、構成タスク、および並行稼働する各ワーカーがいつ開始され、いつ終了したか。
* どのデータソース（URL、ETag、ファイルサイズ、ハッシュ値など）から取得されたか。
* 水平スケールされたタスクワーカープール（`workers: N`）全体の集約メトリクスとスループット。
* `Rettle::Message` エンベロープを通じて伝播するエンドツーエンドの処理遅延（レイテンシ）と多段ホップのルーティング証跡。
* 処理結果、スループットメトリクス、または失敗時のエラー詳細。

高頻度かつ詳細なテキストログを扱う `Logger` サブシステムとは異なり、`Report` サブシステムは **「ETL としての証拠取り（データ証跡、実行証拠、監査可能性）」** に主眼を置きます。生ログを解析することなく、運用者や後続システムがパイプラインの実行結果を照会・検証できるよう、マイルストーン単位のメタデータ、ワーカープール統計、およびライフサイクル状態を記録します。

---

## 2. 対象ユーザーとスコープ

### 2.1 対象ユーザー
* **バッチ・データエンジニア**: 正式な監査ログ、実行履歴、ワーカープール全体のスループット統計、運用監視を必要とする高信頼な ETL パイプラインを構築する開発者。
* **Rails アプリケーション開発者**: ActiveJob / Solid Queue でバックグラウンドジョブを実行し、ETL の実行履歴やデータリネージをカスタムテーブルに自動永続化したい開発者。

### 2.2 スコープ内（In Scope）
* **Reporter パターンと切り替え可能なバックエンド**:
  * `Rettle::Reporter::Base`: レポート通知契約を定義する抽象インターフェース。
  * `Rettle::Reporter::ActiveRecordReporter`: 専用のバックグラウンド書き込みスレッドを介して、設定された ActiveRecord モデル/テーブルへ実行レポートを永続化。
  * `Rettle::Reporter::LoggerReporter`: DB モデル未設定時に、構造化されたライフサイクルイベントとメトリクスを `Rettle.logger` に出力するデフォルトフォールバック。
* **設定レイヤー (`Rettle::Configuration`)**:
  * グローバルおよびインスタンス単位の設定（`Rettle.configure` ブロック、`Rettle::Configuration.new`）。
  * レポート対象モデルや非同期フラグの柔軟な指定（例: `config.report_model = JobExecutionHistory`, `config.report_async = true/false`）。
* **宣言的 DSL（`Rettle.new`）との統合**:
  * 宣言的タスク定義（`etl.task(:extract, 'name', to: ...)`）に対する透過的なレポート連携。
  * タスクのレポートAPI: `task.report(...)` を使うことで接続定義を参照せずに記録できます。外部状態の安全な利用は作成者の責任です。
* **タスクワーカープールの可観測性 (`workers: N`)**:
  * 並行ワーカープールのライフサイクル追跡: 各ワーカー（`worker_index`）の個別ライフサイクルと、全ワーカー終了時に発行されるタスク全体の完了報告。
  * スレッドセーフなメトリクス集約: 各ワーカーからの `task.report` を安全に合流させ、タスク全体の集約値（処理総件数など）とワーカー別内訳（`worker_metrics`）を同時に記録。
  * 専用スレッド書き込みによる DB コネクション保護: ワーカー数が多数（例: 32 並列）であっても、ActiveRecord コネクションプールを消費せず 1 本の専用バックグラウンドスレッドで永続化。
* **メッセージリネージとレイテンシ追跡 (`Rettle::Message`)**:
  * 取り込み・伝播の監査: メッセージのリネージホップ（`message.hops`）、送信元タスク識別子（`message.from`）、および取り込みタイムスタンプ（`message.timestamp`）の記録。
  * パイプライン全体およびステージ間の遅延（レイテンシ）を追跡し、スループットボトルネックや SLA 遵守を監査可能に。
* **フレームワークによる自動レポート（ライフサイクルフック）**:
  * パイプラインライフサイクル: `pipeline_started`, `pipeline_finished`, `pipeline_failed`。
  * タスクライフサイクル: `task_started`, `task_finished`, `task_failed`。
  * タスク所要時間、タイムスタンプ、ステータス、例外情報の自動収集。
  * 組み込みルーチン連携: ダウンロード処理時に取得元 URI、ETag、ファイルサイズ、チェックサムを自動記録。
* **ユーザー向け明示的レポート API (`task.report`)**:
  * タスク内からマイルストーンデータ、処理件数、ドメイン固有の証拠を記録できる直感的なインターフェース（`task.report(metrics = {}, **metadata)`）。
* **実行識別子とコンテキストの伝播**:
  * パイプライン実行ごとに一意な `execution_id` を自動採番。
  * 呼び出し元から任意の外部コンテキスト（例: `job_id`, `queue_name`, パラメータ）を渡し、レポートレコードへ紐付け。

### 2.3 スコープ外（Out of Scope）
* 1行ごとの高頻度テキストログ出力（`Logger` サブシステムに委譲）。
* Rettle コアにおける `activerecord` gem へのハードな依存（ダックタイピングとオプショナルなアダプタ設計によりフレームワーク非依存を維持）。
* 固定のデータベースマイグレーションやテーブルスキーマの強制（ホストアプリケーション側の要件に柔軟にマッピング可能とする）。
* インラインの分散トレーシングバックエンド直接統合（OpenTelemetry/Jaeger への直接送信はコア外とし、`Rettle::Reporter::Base` を実装する外部アダプタ等で対応）。

---

## 3. 主要機能と機能マップ

| 機能領域 | 機能 | 動作仕様 | 優先度 |
| :--- | :--- | :--- | :--- |
| **Reporter 抽象インターフェース** | `Rettle::Reporter::Base` | レポートイベント配信のための基底インターフェース | 高 |
| **デフォルト Log Reporter** | `Rettle::Reporter::LoggerReporter` | DB モデル未指定時に `Rettle.logger` 経由で構造化イベントを出力 | 高 |
| **ActiveRecord Reporter** | `Rettle::Reporter::ActiveRecordReporter` | 専用非同期スレッドを介して指定された ActiveRecord モデルへレポートを永続化 | 高 |
| **設定管理の統合** | `Rettle.configure` / `Rettle::Configuration` | `report_model` や `report_async` を含む全体・個別インスタンス設定を管理 | 高 |
| **宣言的 DSL サポート** | `Rettle.new` / `etl.task` | 外側の `etl` 参照なしに、宣言的タスクブロックから透過的にレポート機構を呼び出し | 高 |
| **ワーカープールメトリクス集約** | `workers: N` メトリクス集約 | 各ワーカーの `task.report` を合流させ、タスク全体の集約統計とワーカー別内訳を記録 | 高 |
| **メッセージリネージ追跡** | `Rettle::Message` 監査 | 送信元（`from`）、ホップ履歴（`lineage`）、生成時刻からレイテンシや伝播証跡を記録 | 高 |
| **自動ライフサイクルレポート** | パイプライン・タスクライフサイクルフック | 開始、終了、失敗イベントをタイムスタンプやエラーと共に自動記録 | 高 |
| **データ取得証跡の自動収集** | ダウンローダー連携 | 取得元 URL、ファイルサイズ、ETag、チェックサム等のメタデータを自動レポート | 高 |
| **明示的タスクレポート** | `task.report(data)` | カスタムメトリクス、処理件数、マイルストーン証拠の記録 | 高 |
| **実行コンテキスト伝播** | `pipeline.run(context: {...})` | 外部識別子（`job_id` 等）を全タスクレポートへ引き継ぎ | 中 |
| **カスタム Reporter 注入** | `config.reporter = CustomReporter.new` | Webhook、StatsD、OpenTelemetry 等の独自 Reporter への差し替え | 中 |

---

## 4. アーキテクチャと設計方針

### 4.1 Reporter パターンアーキテクチャとイベント契約
* 設定に基づき、フレームワークはアクティブな Reporter インスタンス（`@reporter`）を保持：
  * `report_model` が指定されている場合、`ActiveRecordReporter` を初期化。
  * 明示的な `reporter` インスタンスが渡された場合、それを使用。
  * いずれも指定されていない場合、デフォルトで `LoggerReporter` を使用。
* Reporter が受け取る主要イベント契約（`Rettle::Reporter::Base`）:
  * `#report_pipeline_start(execution_id, context)`
  * `#report_pipeline_finish(execution_id, status, error: nil)`
  * `#report_task_start(execution_id, task_type, task_name, started_at)`
  * `#report_task_finish(execution_id, task_name, status, finished_at, duration, metrics: {}, error: nil)`
  * `#report_task_event(execution_id, task_name, event_data)`
  * `#flush(timeout: 5)`

### 4.2 タスクワーカープールのライフサイクルとメトリクス集約
タスクが並行ワーカープール（`workers: N`）で構成されている場合：
1. **ライフサイクルの追跡**:
   * タスク全体の開始および各ワーカーの初期化を記録。
   * プール内の**すべてのワーカー**が処理を終え、入力チャネルをドレインし終えた時点で、タスク全体の完了（`#report_task_finish`）を記録。
2. **スレッドセーフなメトリクス集約**:
   * 並行する各ワーカーが `task.report(key => val)` を呼び出す。
   * タスクプロキシはスレッドセーフなアキュムレータを保持：
     * 数値メトリクス（例: `records_processed`, `bytes_written`）はワーカー間で安全に加算され、トップレベルのタスク集約値として合流。
     * 構造化データや非数値メトリクスは、ワーカーインデックス単位の `worker_metrics: { 0 => {...}, 1 => {...} }` に整理。
   * タスクプール終了時に、集約されたメトリクスハッシュが `#report_task_finish` へ渡される。
3. **DB コネクションの保護**:
   * 32 並列（`workers: 32`）などで動作している場合でも、ワーカー各スレッドが直接 ActiveRecord コネクションを取得することはありません。イベントはすべて `AsyncWriter` のキューに集約され、単一の専用スレッドが書き込みを行います。

### 4.3 メッセージリネージとレイテンシ追跡
`Rettle::Message` の導入に伴う証跡連携：
1. **リネージメタデータ**:
   * メッセージごとに生成時刻（`timestamp`）、直前の送信タスク（`from`）、元の送信タスク（`origin`）、ホップ履歴（`hops`）を保持。
2. **自動ステージレイテンシ**:
   * 後続タスクにおいて、直前の送信からの経過時間（`transit_duration = Time.now - message.sent_at`）を自動算出可能。
   * タスクのレポートメトリクスとして、最小・最大・平均のメッセージ遅延時間を集約記録。
3. **ファンイン / ソース別分布**:
   * 複数の上流タスクから合流（Fan-in）する場合、下流タスクは `message.from` ごとに受信件数を集計（例: `sources: { task_a: 1200, task_b: 800 }`）し、複数データソースのマージ証跡を検証可能な形でレポート。

### 4.4 `task.report` による明示的レポート
* `task.report` は **証拠・メトリクス収集** を目的として設計されています：
  * 呼び出し時（例: `task.report(records: 1500, source_etag: "abc")`）、タスク内部のメトリクス状態を更新。
  * 自動受信統計は `:transit` と `:end_to_end` を使用し、存在する場合は同名のカスタムメトリクスより優先します。
  * タスク終了時に蓄積されたメトリクスが自動的に `#report_task_finish` に統合されて永続化。
  * 必要に応じて中間マイルストーンイベントを即時に `#report_task_event` に送ることも可能。

### 4.5 専用 AsyncWriter とコネクションプール保護
* `report_async` が有効な場合（デフォルト: `true`）、`ActiveRecordReporter` は内部の `AsyncWriter` を介してイベントを処理：
  * タスク側は正規化されたレポートハッシュをスレッドセーフなインメモリキュー（`Thread::Queue`）へプッシュ。
  * 単一のバックグラウンドスレッドがキューからイベントを取り出し、`ActiveRecord::Base.connection_pool.with_connection { ... }` 内で永続化。
  * これにより、パイプライン内で並行実行されるタスクやワーカー数に関わらず、DB コネクションプールを枯渇させません。
  * パイプライン完了または失敗時には、`#flush` が保留中のイベントを指定時間まで待機します。

* 実行時に自動生成したレポーターはflush後にクローズします。指定されたレポーターは再利用でき、クローズは所有者が行います。flushは指定時間まで待機しますが、キュー満杯時の新規イベント破棄や保存失敗・タイムアウトによる損失は防げません。

### 4.6 データベーススキーマの柔軟性
* 密結合を防ぐため、`ActiveRecordReporter` は固定スキーマを強制せず、リフレクションを用いて属性をマッピングします：
  * 標準属性: `execution_id`, `task_name`, `task_type`, `status` (`running`, `success`, `failed`), `started_at`, `finished_at`, `duration_seconds`, `error_message`, `error_backtrace`, `metrics` (JSON/JSONB カラム等)。
  * モデル側に定義されていない属性は安全にスキップされるか、柔軟なメタデータ属性へ格納。

---

## 5. 非機能要件と運用上の考慮事項

### 5.1 スレッドセーフと DB コネクションプール管理
* Rettle はパイプラインタスクおよびワーカープールをマルチスレッドで並行実行します。
* `ActiveRecordReporter` は、DB 操作を専用の単一ライタースレッドかつ `ActiveRecord::Base.connection_pool.with_connection` 内に限定することで、コネクションの競合やリークを完全に防止します。

### 5.2 フェイルセーフ設計（主処理の保護）
* レポート操作の失敗によって ETL パイプライン本体がクラッシュしてはなりません。
* DB タイムアウトやバリデーションエラー等の例外が発生した場合、例外を捕捉して `Rettle.logger` にエラーを出力し、デフォルトではパイプラインの実行を中断させません。

### 5.3 軽量性とフレームワーク非依存
* Rettle コアは Rails や ActiveRecord への必須依存を持ちません。
* ActiveRecord が存在しないプレーンな Ruby 環境でも、`LoggerReporter` によりオーバーヘッドなしで動作します。

---

## 6. 主な利用シナリオ

### シナリオ 1: 宣言的 DSL とタスクワーカープールを備えた単体 Ruby パイプライン
```ruby
require 'rettle'

pipeline = Rettle.new
etl = pipeline
# ダウンロード証跡を自動記録する Extract タスク
etl.task :extract, 'fetch_orders', to: 'parse_orders' do |task|
  task.download(url: "https://example.com/daily_orders.csv", dir: "/tmp/orders").each do |path|
    task.send({ path: path })
  end
  task.report(source_file: "daily_orders.csv")
end

# 4 ワーカーで並行処理する Transform タスク
etl.task :transform, 'parse_orders', workers: 4, to: 'load_orders' do |task|
  task.each_recv do |message|
    # メッセージを変換
    message[:status] = :validated
    task.send(message)
    task.report(records: (task.metrics[:records] || 0) + 1) # ワーカー間で合算
  end
end

# リネージと遅延を記録する Load タスク
etl.task :load, 'load_orders' do |task|
  task.each_recv do |message|
    # message.from や message.hops から完全な証跡を取得可能
    save_to_warehouse(message)
    task.report(loaded_records: (task.metrics[:loaded_records] || 0) + 1)
  end
end

pipeline.run
# Rettle.logger を通じて、構造化されたライフサイクルログ、集約されたワーカーメトリクス、
# およびタスク実行サマリーが自動出力される
```

### シナリオ 2: Rails バッチ環境と ActiveRecord Reporter、ワーカープール、メッセージリネージ
```ruby
# config/initializers/rettle.rb
Rettle.configure do |config|
  config.report_model = BatchJobExecution
  config.report_async = true
end

# ActiveJob / Solid Queue 内での実行
class DailyOrderSyncJob < ApplicationJob
  def perform
    pipeline = Rettle.new
    etl = pipeline
    etl.task :extract, 'download_catalog', to: 'process_catalog' do |task|
      task.download(url: "https://example.com/catalog.zip", dir: "/tmp/catalog").each do |path|
        task.send(path)
      end
    end

    etl.task :transform, 'process_catalog', workers: :cpu, to: 'persist_catalog' do |task|
      task.each_recv do |message|
        transformed = parse_catalog_row(message)
        task.send(transformed)
        task.report(processed_rows: (task.metrics[:processed_rows] || 0) + 1)
      end
    end

    etl.task :load, 'persist_catalog' do |task|
      task.each_recv do |message|
        save_record(message)
        task.report(
          saved_rows: (task.metrics[:saved_rows] || 0) + 1,
          upstream_source: message.from,
          transit_latency: Time.now - message.timestamp
        )
      end
    end

    pipeline.run(context: { job_id: job_id, queue: queue_name })
  end
end
# batch_job_executions テーブルへ開始・完了・ワーカープールの集約メトリクス（processed_rows 等）、
# ダウンロード証跡、メッセージ遅延、エラー状態が自動永続化される
```

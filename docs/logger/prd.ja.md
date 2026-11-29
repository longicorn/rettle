# 要求仕様書 (PRD) - Rettle Logger サブシステム

[English](prd.md)

## 1. 概要と目的

### 1.1 概要
Logger サブシステムは、Rettle ETL フレームワークに対して統一的かつ設定可能でスレッドセーフなロギング機構を提供します。Ruby 標準の `Logger` およびアプリケーション層のロガー（`Rails.logger` など）とシームレスに連携する標準的なロギング抽象化を確立し、これまでの `puts` や `p` によるアドホックな標準出力/エラー出力を構造化され、ワーカーを識別可能なコンテキスト付きログへと刷新します。

### 1.2 目的と背景
バッチや ETL ワークフロー（ActiveJob / Solid Queue 等を用いた Rails バッチ基盤など）において、ジョブには可観測性と制御可能なログ出力が不可欠です。宣言的 DSL 定義（`Rettle.new`）、事前 DAG トポロジ構築、タスクワーカープール（`workers: N`）による水平並行性、および透過的メッセージラッピング（`Rettle::Message`）の導入に伴い、並行動作するワーカー、チャネルの進行状況、メッセージのリネージを明確に把握できるログ機能が求められます。

本サブシステムは以下の目的を達成します：
* **ロギングの標準化**: Rettle 内のハードコードされた `puts` や `p` の呼び出しを、設定可能なロガーインターフェースに置き換えます。
* **フレームワーク非依存**: Rails への直接的な依存を持たず、Ruby 標準の `Logger` で即座に動作しつつ、`Rails.logger` やカスタムロガーの注入を容易に可能にします。
* **ワーカー識別可能なタスク可観測性**: ログメッセージにタスクコンテキスト（`type`、`name`、および `worker_index`）を自動付与し、マルチスレッド並行実行や競合コンシューマの負荷分散を正確に追跡可能にします。
* **タスクのログインターフェース**: `task.logger` により外側のパイプライン参照なしでログを出せます。Rubyは外部状態の捕捉を許すため、作成者が管理します。
* **開発者に扱いやすい API**: 簡潔に記述できるショートハンド（`task.logger("message")`）と、標準的なログレベル別メソッド（`task.logger.info("message")`）の双方をサポートします。

---

## 2. 対象ユーザーとスコープ

### 2.1 対象ユーザー
* **Ruby / Rails 開発者**: アプリケーション標準に準拠した統一ログ出力を必要とするバックグラウンドジョブやデータパイプラインを構築するエンジニア。
* **運用・信頼性エンジニア**: 並行バッチ実行の監視、ワーカープール例外の診断、競合コンシューマ負荷の観測、および外部ログ収集基盤へのログ配信を行うエンジニア。

### 2.2 スコープ内（In Scope）
* **設定レイヤー**:
  * クラスレベルのグローバル設定（`Rettle.logger = ...`）
  * インスタンスレベルの設定オーバーライド（`pipeline.run(logger: ...)`）
  * 未設定時の安全なデフォルト動作（`Logger.new($stdout)`）
* **タスク向けロギングインターフェース（`Task#logger`）**:
  * ショートハンドメソッド呼び出し: `task.logger(message, level: :info)`
  * オブジェクトアクセサ形式の呼び出し: `task.logger.info(...)`, `task.logger.warn(...)`, `task.logger.error(...)`, `task.logger.debug(...)`
  * タスクおよびワーカーコンテキストの自動付与: `[Rettle][<type>:<name>#<worker_index>] <message>`（単一ワーカー時は `[Rettle][<type>:<name>]`）
* **メッセージ可観測性連携**:
  * `Rettle::Message` のメタデータ（`data.from` や `data.hops` など）とのシームレスなログ出力連携
* **フレームワーク内部の可観測性**:
  * パイプラインライフサイクルログ（DAG トポロジ解決、チャネル割り当て、ワーカープールスレッド起動、協調的 EOF 伝播、パイプライン完了）
  * エラー・障害ログ（ワーカー情報とバックトレース付きのタスク例外通知、watchdog による停止通知）
* **互換性と Duck Typing**:
  * 標準的な Ruby `Logger` インターフェース（`debug`, `info`, `warn`, `error`, `fatal`）を備えた任意のロガーとの互換性

### 2.3 スコープ外（Out of Scope）
* `ActiveSupport::Logger` や Rails gem への直接的なランタイム依存（フレームワーク非依存を維持）。
* Rettle コア内での専用データベーステーブルやリモートエンドポイントへのログ永続化（ロガー出力先の設定やカスタム Logger 実装に委譲）。
* 複雑なログフォーマット DSL や外部ログ解析プロトコルの直接実装。

---

## 3. 主要機能と機能マップ

| 機能領域 | 機能 | 振る舞い | 優先度 |
| :--- | :--- | :--- | :--- |
| **グローバルロガー設定** | `Rettle.logger = logger` | プロセス全体のデフォルトロガーインスタンスを設定 | 高 |
| **インスタンスロガー上書き** | `pipeline.run(logger: custom)` | 特定のパイプラインインスタンスのロガーを上書き | 高 |
| **デフォルトフォールバック** | `Logger.new($stdout)` | 設定不要で即座に標準出力へログを出力 | 高 |
| **タスク直接ログ（ショートハンド）** | `task.logger(msg, [level])` | コンテキスト付きで即座にログ出力（デフォルト: `:info`） | 高 |
| **タスクロガーオブジェクト参照** | `task.logger.info(msg)` | 自動コンテキスト付きで基底ロガーのメソッドを呼び出し | 高 |
| **ワーカーコンテキストタグ付け** | `[Rettle][<type>:<name>#<idx>]` | タスク種別、タスク名、およびワーカーインデックスをプレフィックスとして自動付与 | 高 |
| **フレームワーク内部イベントログ** | ライフサイクルおよびエラーログ | DAG 解決、ワーカープール起動、EOF 伝播、例外を適切にログ出力 | 高 |

---

## 4. アーキテクチャと詳細仕様

### 4.1 設定階層と解決順序
ETL パイプライン実行時に使用されるアクティブなロガーは、以下の優先順位に従って解決されます：
1. **インスタンスレベル**: `pipeline.run(logger: ...)` に渡された `logger`
2. **クラスレベル**: 明示的に設定された `Rettle.logger`
3. **デフォルト**: Ruby 標準の `Logger.new($stdout)`（デフォルトログレベル: `Logger::INFO`）

```ruby
# アプリケーション初期化（Rails の config/initializers/rettle.rb など）
Rettle.logger = Rails.logger

# 個別のパイプライン定義での上書き
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'fetch_records' do |task|
  task.logger.info("Extracting with custom logger")
end
pipeline.run(logger: custom_logger)
```

### 4.2 タスクコンテキストロギング（`Task#logger`）
タスク定義ブロック内では、`task.logger` が主要なロギングエントリーポイントとなります。各ワーカーに専用のロガープロキシがあり、`task.logger` はタスク種別、名前、およびワーカープールインデックスを自動的にカプセル化します。

```ruby
etl = Rettle.new
etl.task :extract, 'source_api', to: 'enrich' do |task|
  task.logger("Fetching raw items from upstream API...")
  # 生データの送信
  task.send({ id: 101, val: "abc" })
end

# ワーカープールを用いた並行処理
etl.task :transform, 'enrich', workers: 2, to: 'sink' do |task|
  task.each_recv do |data|
    # ペイロードとともにメッセージメタデータへアクセス
    task.logger.info("Received item #{data[:id]} from #{data.from} (lineage: #{data.hops.join('->')})")
    task.send(data)
  end
end

etl.task :load, 'sink' do |task|
  task.each_recv do |data|
    task.logger("Persisted item #{data[:id]}")
  end
end
```

#### コンテキストフォーマットとワーカー識別
タスクから呼び出された際、ロガーラッパーは自動的にメッセージ先頭へ `[Rettle][<type>:<name>#<worker_index>]` を付与します：
* `workers: 1`（デフォルト）のタスクの場合、インデックスは省略（`[Rettle][<type>:<name>]`）されるか、`#0` として表示されます。
* `workers: N`（`N > 1`）のタスクの場合、並行動作する競合コンシューマワーカーを識別するために `#<worker_index>`（0 から `N - 1`）が付与されます。

```text
I, [2026-11-21T16:30:00.000000 #12345]  INFO -- : [Rettle][extract:source_api] Fetching raw items from upstream API...
I, [2026-11-21T16:30:00.005000 #12345]  INFO -- : [Rettle][transform:enrich#0] Received item 101 from source_api (lineage: source_api)
I, [2026-11-21T16:30:00.008000 #12345]  INFO -- : [Rettle][transform:enrich#1] Received item 102 from source_api (lineage: source_api)
W, [2026-11-21T16:30:05.000000 #12345]  WARN -- : [Rettle][transform:enrich#1] Upstream rate limit threshold nearing capacity
I, [2026-11-21T16:30:05.012000 #12345]  INFO -- : [Rettle][load:sink] Persisted item 101
```

#### デュアルモード呼び出し仕様
`Task#logger` は両方の呼び出し形式を自然にサポートします：
* **直接メッセージ出力（ショートハンド）**: 引数が与えられた場合（`task.logger(message, level: :info)` など）、指定されたログレベルでメッセージを直接出力します。
* **ロガープロキシ参照**: 引数なしで呼び出された場合（`task.logger`）、標準のロガーメソッド（`debug`, `info`, `warn`, `error`, `fatal`）に応答するコンテキスト付きロガープロキシを返します。

### 4.3 フレームワーク内部ロギング
Rettle パイプラインランタイムは、以下の運用イベントに設定されたロガーを使用します：
* **`DEBUG`**: 事前 DAG トポロジの検証、チャネル配線、ワーカープールスレッドの初期化（例: `Spawning worker #0 for transform:enrich`）、およびチャネルごとの EOF 追跡。
* **`INFO`**: パイプライン実行の開始、ワーカープールディスパッチの確認、協調的パイプライン EOF 完了通知、および実行完了サマリ。
* **`WARN`**: watchdog の検知による兄弟タスクワーカースレッドへの停止シグナル送信。
* **`ERROR`**: タスクワーカースレッド内で発生した未捕捉例外（ワーカー識別 `[Rettle][transform:enrich#1] Task worker failed`、例外クラス、メッセージ、バックトレースを含む）。

---

## 5. 非機能要件

### 5.1 スレッドセーフ性とマルチワーカー並行性
* タスクおよびワーカープールのスレッドは独立した Ruby `Thread` インスタンス上で並行実行されます。
* すべてのログ書き込みはスレッドセーフでなければなりません。Ruby 標準ライブラリの `Logger` は mutex により書き込みを同期化しますが、Rettle のコンテキストラッパーがスレッド間で競合する可変共有状態を持ち込まないように設計します。

### 5.2 パフォーマンスとオーバーヘッド
* 大量ストリーミング処理時のパフォーマンス低下を防ぐため、文字列連結やフォーマット処理のオーバーヘッドを最小限に抑えます。
* コンテキストプレフィックスは毎回の呼び出しで再計算せず、ワーカーコンテキストごとにキャッシュします。

### 5.3 外部依存ゼロ
* 本サブシステムは Ruby 標準ライブラリ（`logger`）のみに依存し、外部 gem やフレームワークへの依存関係を追加してはなりません。

---

## 6. 成功基準と検証項目

* [ ] `Rettle.logger = ...` によりクラスレベルでロガーを設定できること。
* [ ] `pipeline.run(logger: ...)` によりインスタンスごとにロガーを上書きできること。
* [ ] 未設定時にデフォルトで `Logger.new($stdout)` により実行できること。
* [ ] `task.logger("msg")` がデフォルト `:info` レベルかつコンテキストプレフィックス付きで出力されること。
* [ ] 単一ワーカータスクのプレフィックスが `[Rettle][<type>:<name>]` としてフォーマットされること。
* [ ] 複数ワーカータスクのプレフィックスにワーカーインデックスが含まれること（`[Rettle][<type>:<name>#<worker_index>]`）。
* [ ] `task.logger("msg", level: :warn)` および `task.logger.warn("msg")` が適切なログレベルで出力されること。
* [ ] 未捕捉のタスクワーカー例外がワーカー識別コンテキストおよびバックトレース付きでログ出力されること。
* [ ] フレームワーク内のすべての `puts` および `p` の呼び出しが排除され、ロガー呼び出しに置き換わっていること。
* [ ] マルチスレッドによる並行タスクログ出力時にログ行の破損や同期エラーが発生しないこと。

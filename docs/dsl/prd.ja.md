# 製品要件定義書 (PRD) - Rettle DSL サブシステム

[English](prd.md)

## 基本の定義方法

`etl = Rettle.new`でパイプラインを作り、`etl.task`でタスクを登録します。初回の`etl.run`はチャネルの確保やワーカーの開始前にDAGをコンパイルして検証します。2回目以降は確定済みの定義を再利用し、確定後のタスク追加は拒否します。コールバックと結果の取得にも対応します。

## 1. 概要と目的

### 1.1 概要
DSL（Domain Specific Language: ドメイン固有言語）サブシステムは、Rettle における ETL パイプラインを定義・配線するための、開発者向け主要宣言的インターフェースを提供します。Ruby らしい `Rettle.new`と`etl.task` 構文を中心に設計されており、手続き的な接続コードを記述することなく、タスクの宣言、ワーカーによる水平スケーリング、データフロートポロジの設定を直感的かつ高信頼に実現します。

### 1.2 目的と背景
従来の Rettle においては、手続き的な定義方式が採用されており、タスク実行ロジックとパイプラインのオーケストレーションが密結合していました。この結合により、以下のようなアーキテクチャ上の課題が生じていました。
* **外部コンテキストの意図しないキャプチャ**: タスクブロックが外部スコープのパイプライン変数をキャプチャしたり、外部の変更可能メソッドを呼び出したりすることでコンテキストの隔離が崩れ、将来的なプロセス分離やスレッド分散の妨げとなっていた。
* **手動かつ脆弱な配線**: タスク定義後に接続を手続き的に記述していたため、複雑なトポロジ（ファンイン、ファンアウト）の定義が冗長になり、配線ミスの温床となっていた。
* **事前静的検証（Ahead-of-Time Validation）の欠如**: 循環参照（サイクル）や未定義タスク参照などのトポロジの不整合が、実行時（データストリーミング中やチャネル通信時）になって初めて検出されていた。
* **基本パターンの記述冗長性**: 最も頻出する直列パイプライン（`Extract -> Transform -> Load`）であっても、すべてのステージ間で明示的な接続呼び出しが必要であった。

DSL サブシステムはこれらを解決するため、以下の機能を提供します。
1. **宣言的タスク登録 (`etl.task`)**: タスクのロール種別、名称、並行度、パラメータを統一的かつ明瞭に登録するインターフェース。
2. **宣言的トポロジ指定 (`to:`)**: タスク定義上で直接下流接続先を指定し、単一ターゲットおよびファンアウト配列を簡潔に表現。
3. **定義順による自動接続 (Auto-Connect)**: `to:` を省略した場合に定義された順序（`task_1 -> task_2 -> ... -> task_n`）で自動的に直列接続し、頻出パターンのボイラープレートを大幅に削減。
4. **事前の DAG コンパイルと静的検証**: タスクのスレッド生成やチャネル確保を行う前に、トポロジの静的検証（循環依存検出、未定義タスク参照検出、到達可能性チェック）を完了。
5. **タスク実行の境界**: タスク間のデータ交換に `task` を使います。Rubyブロックは外部状態を参照できるため、安全な共有は作成者の責任です。

---

## 2. アーキテクチャと詳細仕様

### 2.1 パイプライン定義インターフェース (`Rettle.new`)

パイプラインは、クラスレベルのエントリポイント `Rettle.new` を用いて宣言します。

```ruby
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'fetch_data' do |task|
  # タスク実行ロジック
end

etl.task :transform, 'clean_data' do |task|
  # タスク実行ロジック
end

etl.task :load, 'save_db' do |task|
  # タスク実行ロジック
end

pipeline.run(network: :queue)
```

#### 主要な設計特性:
* **定義と実行の分離**: タスク登録時にはスレッドやチャネルを生成しません。
* **明示的なレシーバ**: `etl`インスタンスでタスクを定義し、Rubyのスコープを変更しません。
* **イミュータブルなコンパイル**: 初回の`run`で定義を検証・コンパイルします。

### 2.2 タスク登録インターフェース (`etl.task`)

タスクは `etl.task` メソッドを通じて定義します。

```ruby
etl.task(type, name, to: nil, workers: 1, params: {}) do |task|
  # 実行ブロック
end
```

#### パラメータ仕様:
* **`type`** (`Symbol`): タスクのアーキタイプ（`:extract`, `:transform`, `:load`）。タスクインスタンスに対してロール固有のルーチン（例: `:extract` の `download`、`:load` の `export`）を動的に付与（`extend`）します。
* **`name`** (`String` | `Symbol`): パイプライン内で一意なタスク識別子。内部で String に正規化されます。
* **`to`** (`String` | `Symbol` | `Array<String|Symbol>` | `nil`, デフォルト: `nil`): 下流の接続先タスク名。
* **`workers`** (`Integer` | `Symbol`, デフォルト: `1`): 水平スケーリングのための並行度。正の整数（例: `workers: 4`）またはハードウェアコア数に合わせる `:cpu` を指定可能。
* **`params`** (`Hash`, デフォルト: `{}`): タスク固有の設定値やパラメータ。イミュータブルにタスクインスタンスへ渡され、`task.params` として参照可能。
* **ブロック** (`&block`): タスクの実行ロジック本体。唯一の引数 `task` (`Rettle::Task`) を受け取ります。

#### タスク記述と外部状態:
* パイプラインのデータ交換、ログ、設定、レポートには `task` を使い、接続は実行ブロックの外で宣言します。
* Rubyブロックは外側の変数や共有状態を参照できます。Rettleはこれを禁止しないため、作成者は安全でない可変状態の共有を避け、必要に応じて同期します。

### 2.3 トポロジ宣言とルーティング規則

DSL は以下の 3 つの主要なトポロジ配線機構をサポートします。

#### 1. 定義順による自動接続 (Auto-Connect)
`to:` オプションを省略した場合（`to: nil`）、タスクは宣言された順序で次のタスクへ自動的に接続されます。
```ruby
etl = Rettle.new
etl.task :extract, 'step_1' # -> step_2 へ自動接続
etl.task :transform, 'step_2' # -> step_3 へ自動接続
etl.task :load, 'step_3' # 終端シンク（to: なしの末尾タスク）
```
* **タスク種別に依存しない接続**: `:extract -> :transform -> :load` の標準構造だけでなく、直接の `:extract -> :load` など、定義順に従って柔軟に接続されます。
* **終端シンク**: `to:` が指定されていない末尾のタスクは、下流チャネルを持たない終端シンクとして扱われます。

#### 2. 明示的単一指定とファンイン（多重化）
`to: 'target'` のように単一のターゲットが指定された場合、データはそのターゲットに排他的に送られます。複数の上流タスクが同一の下流ターゲットを指定した場合、**ファンイン（多重化 / Multiplexing）** トポロジが形成されます。
```ruby
etl = Rettle.new
etl.task :extract, 'source_a', to: 'consolidate'
etl.task :extract, 'source_b', to: 'consolidate'

etl.task :transform, 'consolidate', to: 'db_sink' do |task|
  task.each_recv do |data|
    # source_a と source_b から多重化されたデータを受信
    # 送信元は data.from で判定可能
  end
end

etl.task :load, 'db_sink'
```

#### 3. ファンアウト（条件付きルーティングとブロードキャスト）
ターゲットが配列として複数指定された場合（`to: ['target_a', 'target_b']`）、タスクは指定されたすべての下流タスクとの間にチャネルを確立します。
```ruby
etl = Rettle.new
etl.task :transform, 'router', to: ['audit_log', 'db_load'] do |task|
  task.each_recv do |data|
    if data[:critical]
      # すべての宛先（audit_log, db_load）へ一斉配信（ブロードキャスト）
      task.send(data)
    else
      # db_load へ個別ルーティング
      task.send(data, to: 'db_load')
    end
  end
end
```

### 2.4 事前 DAG 静的検証とコンパイル

パイプラインの実行を開始する前に、DSL コンパイラはグラフ構造に対して厳格な整合性チェックを行います。

```
[DSL 定義ブロック]
         │
         ▼
[グラフモデル構築] ─────────► [静的 DAG 検証エンジン]
                                      │
           ┌──────────────────────────┴──────────────────────────┐
           ▼                                                     ▼
     [検証成功]                                            [検証失敗]
           │                                                     │
           ▼                                                     ▼
[コンパイル済み Pipeline]                                 [静的 DAG エラー送出]
(pipeline.run 可能状態)                                   - CyclicDependencyError
                                                         - UndefinedTaskError
                                                         - DuplicateTaskError
                                                         - DisconnectedGraphError
```

#### 検証ルール:
1. **タスク名の一意性**: 同一パイプライン内でタスク名が重複してはなりません。重複した場合は `Rettle::DSL::DuplicateTaskError` を送出します。
2. **参照整合性（未解決ターゲットの排除）**: `to:` オプションで指定されたすべてのターゲット名は、登録済みのタスクとして存在しなければなりません。未解決の参照がある場合は `Rettle::DSL::UndefinedTaskError` を送出します。
3. **非巡回性の保証（サイクル検知）**: トポロジは有向非巡回グラフ（DAG）でなければなりません。循環参照（例: `A -> B -> C -> A`）は Tarjan 法または Kahn 法によって検出され、循環パス情報を付加した `Rettle::DSL::CyclicDependencyError` を送出します。
4. **孤立ノードの排除（到達性）**: 単一タスクのみで構成されるパイプラインを除き、すべてのタスクは少なくとも 1 つの入力または出力接続を持たなければなりません。接続から孤立したタスクがある場合は `Rettle::DSL::DisconnectedGraphError` を送出します。
5. **ワーカープール設定の検証**: `workers:` には正の整数または `:cpu` が指定されている必要があります。不正な値の場合は `ArgumentError` を送出します。

### 2.5 パイプライン実行インターフェース

コンパイルにより、設定済みで実行可能な `Rettle::Pipeline` インスタンスが生成されます。

```ruby
pipeline = Rettle.new
etl = pipeline
# ... タスク定義 ...

# 実行
results = pipeline.run(
  network: :queue,       # チャネルバックエンド (:queue または :pipe)
  queue_size: 256,       # SizedQueue のバッファサイズ
  logger: custom_logger, # 任意のカスタムロガー
  reporter: custom_rep   # 任意のカスタムレポーター
)
```

---

## 3. ドメインモデルと用語定義

| 概念 | Ruby 名称 / 構文 | 説明 |
| :--- | :--- | :--- |
| **DSL エントリポイント** | `Rettle.new` | タスクの登録と実行を行うインスタンスを生成する。 |
| **パイプラインビルダー** | `Rettle::DSL::Builder` | タスク定義と配線を収集する内部オブジェクト。 |
| **タスク定義** | `Rettle::DSL::TaskDefinition` | ユーザーが指定したタスク設定（`type`, `name`, `to`, `workers`, `params`, `block`）をカプセル化する値オブジェクト。 |
| **トポロジ** | `Rettle::DSL::Topology` | タスクノードおよび有向通信エッジを表現する有向グラフ構造。 |
| **自動接続 (Auto-Connect)** | `Auto-Connect` | `to:` が省略された際に、定義された順序に基づいて連続するタスク間に暗黙的なエッジを張る仕組み。 |
| **DAG 検証エンジン** | `Rettle::DSL::DAGValidator` | サイクル、未定義ターゲット、孤立ノードを静的に検査する解析エンジン。 |
| **コンパイル済みパイプライン** | `Rettle::Pipeline` | 完全な検証を通過し、`.run` 呼び出し時にチャネル開設、ワーカースレッド起動、監視機構の起動を行うイミュータブルな実行計画。 |
| **循環依存エラー** | `Rettle::DSL::CyclicDependencyError` | パイプラインのトポロジに循環ループが検出された際に発生する例外。 |
| **未定義タスクエラー** | `Rettle::DSL::UndefinedTaskError` | `to:` に指定されたターゲットが存在しない場合に発生する例外。 |

---

## 4. 要件定義

### 4.1 機能要件 (FR)

* **FR-DSL-001 (宣言的定義構文)**: フレームワークは主要パイプライン定義構文として `Rettle.new`と`etl.task` を提供しなければならない。
* **FR-DSL-002 (統一タスク登録メソッド)**: ビルダーは `:extract`, `:transform`, `:load` のタスクを登録するための `etl.task(type, name, to: nil, workers: 1, params: {}, &block)` を提供しなければならない。
* **FR-DSL-003 (定義順による自動接続)**: `to:` が省略された場合、定義された時系列順に従って直後のタスクへ自動的に接続しなければならない。
* **FR-DSL-004 (明示的ルーティングと多重化)**: `to:` オプションは単一ターゲット（文字列またはシンボル）およびファンアウト用の配列指定をサポートしなければならない。また、複数タスクが同一ターゲットを指定した場合はファンイン多重化として処理しなければならない。
* **FR-DSL-005 (事前の DAG 静的検証)**: タスクロジックの実行やリソース確保を行う前に、以下の静的検証を行わなければならない:
  * 重複タスク名が存在しないこと (`DuplicateTaskError`)。
  * すべての `to:` ターゲットが実在すること (`UndefinedTaskError`)。
  * 循環依存が存在しないこと (`CyclicDependencyError`)。
  * 孤立ノードが存在しないこと (`DisconnectedGraphError`)。
* **FR-DSL-006 (タスク実行の境界)**: 実行ブロックはパイプライン操作用の `task` 引数を受け取らなければならない。外部状態は参照可能であり、安全な利用は作成者の責任とする。
* **FR-DSL-007 (ワーカープール指定)**: `workers:` パラメータとして正の整数または `:cpu` を受け付け、タスク生成およびチャネルトポロジへスケーリング設定を直接伝播しなければならない。
* **FR-DSL-008 (実行可能パイプラインオブジェクト)**: `Rettle.new`はネットワークと監視設定を指定できる`run`を備えたオブジェクトを返す。

### 4.2 非機能要件 (NFR)

* **NFR-DSL-001 (ストリーミング処理時のゼロオーバーヘッド)**: すべてのトポロジ解析、自動接続解決、DAG 静的検証は定義・コンパイル時に完了させ、データストリーミング実行時に一切のオーバーヘッドを与えてはならない。
* **NFR-DSL-002 (明瞭で対処可能なエラーメッセージ)**: トポロジ検証失敗時には、具体的なエラー詳細（循環パス `task_a -> task_b -> task_c -> task_a` の明示など）を提供しなければならない。
* **NFR-DSL-003 (スレッドセーフティ)**: パイプラインのコンパイル結果はイミュータブルなグラフ記述子を生成し、並行スレッドやプロセスワーカー間で安全に共有・実行できなければならない。
* **NFR-DSL-004 (クリーンな名前空間と非侵入性)**: DSL は Ruby のコアクラスを汚染したり、グローバルなメソッド上書きを行ったりしてはならない。

---

## 5. 主要シナリオとコード例

### シナリオ 1: 定義順自動接続による標準直列パイプライン
```ruby
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'download_csv' do |task|
  task.download(url: 'https://example.com/data.zip', dir: '/tmp/data').each do |file|
    CSV.foreach(file, headers: true) { |row| task.send(row.to_h) }
  end
end

etl.task :transform, 'sanitize_records' do |task|
  task.each_recv do |record|
    record[:email] = record[:email].to_s.strip.downcase
    task.send(record)
  end
end

etl.task :load, 'insert_db' do |task|
  task.export(size: 1000) do |batch|
    User.insert_all(batch)
  end
end

pipeline.run
```

### シナリオ 2: メッセージ送信元判定を伴うファンイン多重化
```ruby
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'crm_source', to: 'normalize' do |task|
  CRM.each_customer { |c| task.send(c) }
end

etl.task :extract, 'billing_source', to: 'normalize' do |task|
  Billing.each_invoice { |inv| task.send(inv) }
end

etl.task :transform, 'normalize', to: 'load_warehouse' do |task|
  task.each_recv do |data|
    # 透過的メッセージラッパーにより、data へのメソッド呼び出しを委譲しつつ .from を参照可能
    case data.from
    when 'crm_source'
      task.send({ type: :customer, payload: data.attributes })
    when 'billing_source'
      task.send({ type: :invoice, payload: data.attributes })
    end
  end
end

etl.task :load, 'load_warehouse' do |task|
  task.each_recv { |msg| Warehouse.ingest(msg) }
end

pipeline.run
```

### シナリオ 3: ファンアウトによる条件付きルーティングと一斉配信
```ruby
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'event_stream', to: 'route_events' do |task|
  Events.each { |e| task.send(e) }
end

etl.task :transform, 'route_events', to: ['audit_trail', 'db_sync'] do |task|
  task.each_recv do |event|
    if event[:severity] == :critical
      # audit_trail と db_sync の双方へ一斉配信（ブロードキャスト）
      task.send(event)
    else
      # db_sync のみへ個別ルーティング
      task.send(event, to: 'db_sync')
    end
  end
end

etl.task :load, 'audit_trail', to: [] do |task|
  task.each_recv { |evt| SecurityLogger.log(evt) }
end

etl.task :load, 'db_sync' do |task|
  task.export(size: 500) { |batch| EventModel.insert_all(batch) }
end

pipeline.run
```

### シナリオ 4: タスクワーカープールによる水平スケーリング
```ruby
pipeline = Rettle.new
etl = pipeline
# ファイル一覧を取得する単一抽出タスク (1:N)
etl.task :extract, 'list_files', to: 'parse_files' do |task|
  Dir.glob('/data/large_inputs/*.csv') { |path| task.send(path) }
end

# 8 つの競合ワーカーが CSV を並行パース (N:M)
etl.task :transform, 'parse_files', workers: 8, to: 'heavy_computation' do |task|
  task.each_recv do |path|
    CSV.foreach(path, headers: true) { |row| task.send(row) }
  end
end

# CPU コア数に連動したワーカー群が重いデータ変換を実行 (M:1)
etl.task :transform, 'heavy_computation', workers: :cpu, to: 'bulk_writer' do |task|
  task.each_recv do |row|
    transformed = ComplexTransformer.compute(row)
    task.send(transformed)
  end
end

# 単一のロードタスクが全ワーカーからのデータを集約してバルク挿入
etl.task :load, 'bulk_writer', workers: 1 do |task|
  task.export(size: 2000) { |batch| Record.insert_all(batch) }
end

pipeline.run
```

---

## 6. スコープ境界

### 6.1 スコープ内 (In Scope)
* `Rettle.new`と`etl.task` による宣言的パイプライン構文。
* `etl.task(type, name, to: ..., workers: ..., params: ...)` による統一タスク登録。
* `to:` 省略時における宣言順に基づく自動順次接続 (Auto-Connect)。
* 単一指定、ファンイン多重化、ファンアウト配列を網羅した明示的トポロジ配線。
* 事前 DAG 静的検証（循環検知、未定義ターゲット検知、到達性チェック、重複名検知）。
* `task` を用いたタスク間のデータ交換と、作成者による外部状態の安全管理。
* 定義時（Builder / Definition）と実行時（`Pipeline#run`）の完全な分離。

### 6.2 スコープ外 (Out of Scope)
* データストリーミング実行中の動的グラフ書き換え（DAG の再接続やタスクの動的注入）。
* ドラッグ＆ドロップによるパイプライン構築用 GUI。
* 複数サーバーノードにまたがる分散クラスタ実行。
* 対話的なステップ実行やステップオーバー等のデバッグ機能。

---

## 7. 関連ドキュメントと相互参照

* [全体 PRD (docs/prd.md)](../prd.md) - プロダクトビジョン、全体アーキテクチャ、サブシステム体系。
* [Task サブシステム PRD (docs/task/prd.md)](../task/prd.md) - 抽象実行単位、ワーカープール、タスクブロックインターフェース。
* [Network サブシステム PRD (docs/network/prd.md)](../network/prd.md) - チャネル配線、バッファ付きキュー、多重化、EOF 協調。
* [Message サブシステム PRD (docs/message/prd.md)](../message/prd.md) - 透過的エンベロープ委譲、メタデータ公開（`.from`）、リネージ伝播。

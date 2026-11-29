# 製品要求仕様書 (PRD) - Rettle メッセージサブシステム (Message Subsystem)

[English (Original)](prd.md)

## 1. サブシステムの概要とビジョン

### 1.1 概要
メッセージサブシステム（`Rettle::Message`）は、Rettle ETLパイプラインを流れるすべてのデータアイテムに対して、透過的でメタデータ豊富なエンベロープ（外包）抽象化を提供します。ストリーミングパイプラインが直列チェーン、合流（Fan-In Multiplexing）、分岐（Fan-Out Routing）、並行ワーカープール（Worker Pools）などの多様なトポロジに拡張される中で、下流タスクはドメインペイロード本来のアクセス性を損なうことなく、送信元タスクの識別、発生元、タイムスタンプ、トレースヘッダなどの実行時コンテキストを必要とします。

`Rettle::Message` は Ruby の標準ライブラリである `SimpleDelegator` を継承することで、この二重の要件を解決します。任意のドメインペイロードを透過的にラップし、未知のメソッド呼び出しを下層のオブジェクトへそのまま委譲すると同時に、構造化された来歴・メタデータアクセサ（`.from`, `.origin`, `.raw`, `.hops`, `.timestamp`, `.metadata`）を公開します。

### 1.2 目的とアーキテクチャビジョン
本仕様の策定以前、メッセージの取り扱いとラッピングに関する設計概念は、**Task サブシステム**（`docs/task/`）および **Network サブシステム**（`docs/network/`）の各ドキュメントに分散していました。本書はそれらの要件を集約・統合し、詳細化された単一の権威ある仕様書として確立するものです。

`Rettle::Message` を貫く設計原則は以下の通りです：
* **ボイラープレート不要の透過委譲**: エンベロープを手動でアンラップすることなく、標準的な Ruby コードとしてペイロードを直接操作可能（例: `data[:id]`, `data.price`, `data.each`）。
* **確実な送信元追跡 (Provenance)**: 合流（Fan-In）ステージにあるタスクが `data.from` を参照することで、どのアップストリームタスクから送られたデータかを正確に判別し、ソース別の変換処理をクリーンに適用可能。
* **データ来歴・多段ホップの監査可能性 (Lineage & Auditability)**: データがパイプライン内を辿った経路（`origin`, `hops`）を記録し、複雑な DAG 全体にわたる監査、レイテンシ計測、デバッグを強力に支援。
* **属性名の競合回避と脱出ハッチ (Disambiguation & Escape)**: ペイロード側が `from` という名称のカラムや属性を持っている場合でも、`data.raw` を経由することで下層のオリジナルデータに曖昧さなく直接アクセス可能。
* **トランスポートとシリアライゼーションの透過性**: スレッド間キュー（`:queue`）、プロセス間パイプ（`:pipe`）、将来の分散ネットワーク通信のいずれにおいても、状態の破損なく透過的に `Marshal` シリアライズ可能。

---

## 2. 対象ユーザーとスコープ

### 2.1 対象ユーザー
* **パイプライン開発者**: 入力ペイロードのデータ構造を変更することなく、合流（Fan-In）トポロジでデータの発生元を識別したい ETL タスク実装者。
* **フレームワーク開発者**: 並行実行バックエンド間において、統一されたメッセージライフサイクルと透過委譲の振る舞いを保証したい Rettle コア開発者。
* **データエンジニア / 監査担当者**: ストリーミングステージを横断するエンドツーエンドのトレース情報やデータ来歴ログを必要とするエンジニア。

### 2.2 スコープ内 (In Scope)
* **透過的デリゲーションモデル**: `SimpleDelegator` を用いたペイロードへのメソッドおよびキーアクセスの透過転送（`[]`, `[]=`, メソッド呼び出し, `Enumerable` 走査など）。
* **来歴およびメタデータアクセサ**:
  * `from`: メッセージを送信した直前の上流タスク名。
  * `origin`: パイプラインに最初にデータを投入した根本の生成元タスク名。
  * `hops`: メッセージが通過してきたタスク名の順序付き履歴配列。
  * `timestamp`: パイプライン開始時にメッセージが生成された時刻（`Time.now`）。
  * `metadata`: 相関ID（Correlation ID）、ルーティングタグ、ステージメトリクス等を格納できる拡張可能な Hash。
  * `raw`: ラップされる前のオリジナルオブジェクトを直接返すアクセサ（`__getobj__`）。
* **自動ラッピングと転送ライフサイクル**:
  * `Task#send` / `Network` チャネルにおける生データの自動 `Rettle::Message` カプセル化。
  * 中間タスクが既存の `Rettle::Message` を転送する際の再ラッピングおよび来歴（`hops`, `from`）の自動更新。
* **メソッド・属性名の競合解決**:
  * ペイロードが `from`, `raw`, `origin` 等の名前を持つ場合の決定論的な優先順位と、`data.raw.<method>` や `data.raw[:<key>]` による安全なアクセス手段。
* **トランスポートシリアライゼーション**:
  * 宣言型タスクは各宛先へコピーを送るため、キューとパイプの両方でペイロードのMarshal互換性が必要です。外部状態の捕捉はこのコピーでは隔離されません。
  * Unix パイプ（`:pipe`）越しのプロセス間通信における Ruby `Marshal` との完全な互換性。
  * マルチプロセスおよびマルチスレッド実行における不変性と共有安全性の担保。

### 2.3 スコープ外 (Out of Scope)
* Ruby `Marshal` 以外の外部スキーマレジストリやシリアライズ形式（Protocol Buffers, Avro, JSON Schema 検証等）の自動適用（これらはユーザー定義のタスクロジックや専用ミドルウェアで対応）。
* 外部メッセージブローカー（Kafka レコードヘッダや AMQP プロパティなど）固有のエンベロープ変換（Extract / Load タスク境界で個別にマッピング）。

---

## 3. コアソリューションと機能マップ

| 機能ケーパビリティ | 提供機能 | 対象環境 | 優先度 |
| :--- | :--- | :--- | :--- |
| **透過的メソッド委譲** | `SimpleDelegator` によるペイロードへのメソッド転送 | マルチスレッド / ローカル / IPC | 高 (ベースライン) |
| **直近の送信元識別** | 直前の上流タスク名を返す `message.from` | Fan-In（合流）トポロジ | 高 (ベースライン) |
| **生データの直接抽出** | ラップ前の生データを返す `message.raw` | 競合キーを持つペイロード | 高 (ベースライン) |
| **根本生成元の追跡** | 最初にデータを投入したタスク名を保持する `message.origin` | 多段・分岐 DAG パイプライン | 高 (ベースライン) |
| **ホップ履歴の監査** | 通過したタスク履歴を順序付きで記録する `message.hops` | 診断・監査ログ収集 | 高 (ベースライン) |
| **拡張可能なメタデータ** | 任意のヘッダ／タグを保持する `message.metadata` (Hash) | トレーシング・条件付きルーティング | 高 (ベースライン) |
| **送信時の自動カプセル化** | 生データ送信時に自動でメッセージ化する `Task#send` | すべてのタスク定義 | 高 (ベースライン) |
| **多段転送の来歴保持** | `origin`, `timestamp`, `metadata` を維持し `from`, `hops` を更新 | 中間変換タスク | 高 (ベースライン) |
| **パイプのシリアライゼーション** | `:pipe` で復元可能な `Marshal` 互換性 | 現在のスレッドワーカー | 高 (ベースライン) |

---

## 4. アーキテクチャと技術設計

### 4.1 透過的デリゲーションパターン

`Rettle::Message` は `SimpleDelegator` を継承し、任意の Ruby オブジェクト（`Hash`, `Array`, `Struct`, ドメインモデル等）をラップします：

```ruby
module Rettle
  class Message < SimpleDelegator
    attr_reader :from, :origin, :hops, :timestamp, :metadata

    def initialize(payload, from:, origin: nil, hops: [], timestamp: nil, metadata: {})
      super(payload)
      @from = from.to_s
      @origin = (origin || from).to_s
      @hops = hops.empty? ? [@origin] : hops.dup
      @timestamp = timestamp || Time.now
      @metadata = metadata.dup
    end

    def raw
      __getobj__
    end
  end
end
```

`SimpleDelegator` は未定義のメソッド呼び出しをすべて下層の `@payload`（`__getobj__`）へ委譲するため、受信側のタスクは生のオブジェクトと全く同じ感覚でメッセージを操作できます：
* `message[:key]` は `@payload[:key]` を呼び出し
* `message.user_id` は `@payload.user_id` を呼び出し
* `message.each { |item| ... }` はコレクションペイロードの走査を委譲

```mermaid
flowchart LR
    Consumer["タスクブロック<br/>task.each_recv do |data|"]

    subgraph MessageWrapper ["Rettle::Message (SimpleDelegator)"]
        direction TB
        Accessors["メタデータアクセサ<br/>.from, .origin, .hops, .timestamp, .metadata, .raw"]
        DelegatorCore["委譲エンジン<br/>__getobj__ / method_missing"]
    end

    subgraph Payload ["生のドメインオブジェクト"]
        RawData["Hash / Struct / Model<br/>例: { id: 101, name: 'Alice', from: 'Tokyo' }"]
    end

    Consumer -->|data.from| Accessors
    Consumer -->|data.raw| Accessors
    Consumer -->|data[:id] / data.name| DelegatorCore
    DelegatorCore -->|呼び出しを委譲| RawData
```

### 4.2 メタデータモデルと属性

1. **`from` (`String`)**:
   - 直前にメッセージを送信したタスクの名前。
   - タスクが下流へメッセージを送信・転送するたびに更新されます。
2. **`origin` (`String`)**:
   - パイプライン内で最初にそのデータを生成・投入したルートタスク名（例: `:extract_orders`）。
   - 下流へ何段転送されても不変のまま保持されます。
3. **`hops` (`Array<String>`)**:
   - そのメッセージを処理して転送したタスク名の順序付き履歴配列（例: `["extract", "normalize", "enrich"]`）。
   - 各中間タスクが転送を行う際に自身のタスク名が末尾に追加されます。
4. **`timestamp` (`Time`)**:
   - パイプライン投入時に記録されたメッセージの生成時刻。
   - 終端のロードタスクにおいて、エンドツーエンドの処理所要時間（レイテンシ: `Time.now - data.timestamp`）の算出に使用できます。
5. **`metadata` (`Hash`)**:
   - 任意のアプリケーションヘッダ（相関ID、パーティションキー、スキーマバージョン、ルーティングフラグ等）を格納できる拡張ストレージ。
6. **`raw` (`Object`)**:
   - デリゲータを経由せず、内包されている生のオブジェクトそのものを返します。

### 4.3 エンベロープのライフサイクルと状態遷移

メッセージのライフサイクルは、生成、多段変換、終端消費の3段階で構成されます：

```mermaid
sequenceDiagram
    autonumber
    participant E as 抽出タスク ("extract_a")
    participant C1 as ネットワークチャネル 1
    participant T as 変換タスク ("normalize")
    participant C2 as ネットワークチャネル 2
    participant L as ロードタスク ("load_db")

    Note over E: 生データ { id: 42 } を生成
    E->>C1: task.send({ id: 42 })
    Note over C1: 自動で Rettle::Message に内包<br/>from: "extract_a", origin: "extract_a", hops: ["extract_a"]

    C1->>T: task.each_recv do |data|
    Note over T: data.from == "extract_a"<br/>data[:id] == 42

    Note over T: ペイロードを変更またはそのまま転送
    T->>C2: task.send(data)
    Note over C2: 再内包 / 来歴更新<br/>from: "normalize", origin: "extract_a", hops: ["extract_a", "normalize"]

    C2->>L: task.each_recv do |data|
    Note over L: data.raw を DB に一括挿入<br/>レイテンシ計測: Time.now - data.timestamp
```

#### ライフサイクル規則:
1. **生成（抽出・ソースタスク）**:
   - `task.send(payload)` に `Rettle::Message` 以外のオブジェクトが渡された場合、システムは自動的に以下を生成します：
     `Rettle::Message.new(payload, from: task.name, origin: task.name, hops: [task.name.to_s])`。
2. **転送（中間変換タスク）**:
   - `task.send(message)` に既存の `Rettle::Message` が渡された場合：
     - ペイロードの内容に関わらず、`Task#send` は元の `@origin`, `@timestamp`, `@metadata` を引き継ぎつつ、`@from = task.name.to_s` を更新し、`@hops` に `task.name.to_s` を追加した新しいメッセージエンベロープを生成して送信します。
   - 完全に新しい生オブジェクト `new_data` を生成して送信する際、来歴を引き継ぎたい場合は明示的オプションを指定可能です（`task.send(new_data, origin: data.origin, metadata: data.metadata)`）。
3. **消費（終端ロードタスク）**:
   - ロードタスクは `Rettle::Message` として受信します。
   - データベースへのバルクインサートやバッチエクスポートを行う場合、`data.raw` を呼び出すことでラッパーを含まない純粋なドメインオブジェクトを取り出して一括処理に渡すことができます。

### 4.4 メソッド競合と解決ルール

`Rettle::Message` は明示的なアクセサメソッド（`from`, `origin`, `hops`, `timestamp`, `metadata`, `raw`）を定義しているため、内包されるペイロード自身が同名のメソッドやキーを持つ場合（例: `from` カラムを持つレコードや `{ from: "sender@example.com", raw: true }` という Hash）に競合が発生します。

決定論的な振る舞いを保証するため、以下の優先規則を定めます：
* **優先順位規則**: `Rettle::Message` 自身に定義されているアクセサメソッドが最優先されます。
  * `data.from` は常に送信元タスク名（`String`）を返します。
  * `data.raw` は常に内包されている生オブジェクトを返します。
* **安全な退避アクセス**:
  * Hash 形式のペイロード: `[]` 演算子は `@payload` に委譲されるため、`data[:from]` でペイロードの値を取得できます。
  * オブジェクト形式のペイロード: `data.raw.from` と呼び出すことで、ペイロード自身の `.from` メソッドを実行できます。
  * いずれの場合も、`data.raw` が確実な脱出ハッチとして機能します。

### 4.5 IPC およびシリアライゼーションの安全性

現在のスレッド実行を含む `:pipe` トランスポートにおいて：
* `Rettle::Message` インスタンスは `Marshal.dump` によってシリアライズされ、Unix パイプ経由でフレーム転送されます。
* Ruby の `SimpleDelegator` は `Marshal` によるダンプ／ロードに標準で対応しており、インスタンス変数 `@from`, `@origin`, `@hops`, `@timestamp`, `@metadata` も完全に保存されます。
* 受信側プロセスでのデシリアライズ後も、`Rettle::Message` のクラス構造や委譲動作、各種メタデータは完全に維持されます。

---

## 5. 詳細なシステム要件

### 5.1 機能要件 (Functional Requirements)

* **MR-1 (委譲とダックタイピング)**:
  * `Rettle::Message` は `SimpleDelegator` を継承し、未定義のすべてのメソッド呼び出しを内包オブジェクトへ委譲すること。
  * 内包オブジェクトが実装しているメソッドに対して、`respond_to?` が正しく `true` を返すこと。
* **MR-2 (来歴アクセサ)**:
  * 読み取り属性として `from` (`String`), `origin` (`String`), `hops` (`Array<String>`), `timestamp` (`Time`), `metadata` (`Hash`) を提供すること。
* **MR-3 (生データの抽出)**:
  * ラップ前の生オブジェクトを返す `raw` メソッド（および `__getobj__`）を提供すること。
* **MR-4 (自動送信ラッピング)**:
  * `Task#send` は、下流チャネルへ書き込む前に生ペイロードを `from: task.name` を持つ `Rettle::Message` で自動的にカプセル化すること。
* **MR-5 (多段転送時の来歴保持)**:
  * 既存の `Rettle::Message` が `Task#send` に渡された場合、初回の `origin`, `timestamp`, `metadata` を維持しつつ、`from` を現在のタスク名に更新し、`hops` に現在のタスク名を追加すること。
* **MR-6 (メタデータの拡張性)**:
  * 任意のカスタムメタデータを付与して送信できること（例: `task.send(data, metadata: { trace_id: "xyz" })`）。
* **MR-7 (メソッド競合の決定論)**:
  * メッセージ自身のアクセサ（`from`, `origin`, `hops`, `timestamp`, `metadata`, `raw`）はペイロード側の同名メソッドに上書きされず、ペイロード側の値は `data[:key]` または `data.raw.<method>` で安全に参照できること。
* **MR-8 (シリアライゼーション互換性)**:
  * プロセス境界を越えたパイプ通信において、`Marshal` を介したシリアライズ・デシリアライズを行ってもメタデータおよび委譲機能が完全に復元されること。

### 5.2 非機能要件 (Non-Functional Requirements)

* **NFR-1 (最小のオブジェクト生成オーバーヘッド)**:
  * ラッパーの割り当てによる CPU およびメモリオーバーヘッドは、ペイロード処理自体に比べて十分に軽微であること。
* **NFR-2 (スレッドおよび並行処理の安全性)**:
  * `workers: N` などのワーカープールで共有されるチャネルバッファを通過する際、複数のワーカーが並行して安全にメッセージを受信・消費できること。
* **NFR-3 (プロセス境界の分離安全性)**:
  * `:pipe` を介したデシリアライズ時に受信側プロセスで独立したオブジェクトグラフが再生成され、プロセス間での不要な参照漏洩が発生しないこと。

---

## 6. インターフェース仕様と利用コード例

### 6.1 クラス定義仕様

```ruby
# lib/rettle/message.rb
require 'delegate'

module Rettle
  class Message < SimpleDelegator
    attr_reader :from, :origin, :hops, :timestamp, :metadata

    def initialize(payload, from:, origin: nil, hops: nil, timestamp: nil, metadata: nil)
      super(payload)
      @from = from.to_s
      @origin = (origin || from).to_s
      @hops = hops ? hops.map(&:to_s) : [@origin]
      @timestamp = timestamp || Time.now
      @metadata = metadata ? metadata.dup : {}
    end

    def raw
      __getobj__
    end

    def inspect
      "#<Rettle::Message from=#{@from.inspect} origin=#{@origin.inspect} hops=#{@hops.inspect} payload=#{raw.inspect}>"
    end
  end
end
```

### 6.2 主なユースケースシナリオ

#### シナリオ 1: Fan-In（合流）における送信元判定と変換
```ruby
etl = Rettle.new
etl.task :extract, 'orders_us', to: 'normalize' do |task|
  task.send({ order_id: 101, amount: 50.0 })
end

etl.task :extract, 'orders_eu', to: 'normalize' do |task|
  task.send({ order_id: 202, amount: 45.0 })
end

etl.task :transform, 'normalize', to: 'load_db' do |task|
  task.each_recv do |data|
    # 透過的なペイロードアクセス
    id = data[:order_id]

    # .from を利用したソース別の処理分岐
    currency = case data.from
               when 'orders_us' then 'USD'
               when 'orders_eu' then 'EUR'
               end

    task.send(data.merge(currency: currency))
  end
end

etl.task :load, 'load_db' do |task|
  task.each_recv do |data|
    # データベース挿入のために生のペイロードを取り出す
    Database.insert(data.raw)
  end
end
```

#### シナリオ 2: 属性名競合時の安全なアクセス
```ruby
# 'from' キーを持つペイロード
raw_record = { from: "sender@example.com", subject: "Invoice", body: "..." }

task.each_recv do |data|
  # data.from は送信元タスク名（例: 'email_extractor'）を返す
  puts "Sent by task: #{data.from}"

  # data[:from] または data.raw[:from] でペイロード側の値を取得
  puts "Email from: #{data[:from]}"
  puts "Original payload: #{data.raw.inspect}"
end
```

#### シナリオ 3: エンドツーエンドのレイテンシ計測と来歴監査
```ruby
task :load, 'audit_sink' do |task|
  task.each_recv do |data|
    latency_ms = (Time.now - data.timestamp) * 1000.0
    puts "[監査] レコード #{data[:id]} は #{data.hops.join(' -> ')} を #{latency_ms.round(2)}ms で通過しました"
  end
end
```

---

## 7. 統合元ドキュメントと参照関係

本書は、以下のドキュメント群に分散していた要件を集約・標準化したものです：
* **全体 PRD**: [docs/prd.md](../prd.md)（第5章 ドメインモデル `Rettle::Message`）
* **Task サブシステム PRD**: [docs/task/prd.md](../task/prd.md)（第4.2節 FR-4 `Task#each_recv` における透過的受信仕様）
* **Task サブシステム ADR**: [docs/task/adr.md](../task/adr.md)（第3.6節 Share-Nothing パラメータ注入と独立したデータ送信）
* **Network サブシステム PRD**: [docs/network/prd.md](../network/prd.md)（第4.4節 透過的メッセージカプセル化と自動ラッピング）
* **Network サブシステム ADR**: [docs/network/adr.md](../network/adr.md)（ADR-NET-008 委譲による透過的メッセージラッピング）

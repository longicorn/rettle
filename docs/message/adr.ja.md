# アーキテクチャ決定レコード (ADR) - Rettle メッセージサブシステム

[English](adr.md)

* **ステータス**: 承認済み (Accepted)
* **決定者**: Rettle コアコントリビューター
* **参照**: `docs/message/prd.ja.md`, `docs/adr.ja.md`, `docs/task/adr.ja.md`, `docs/network/adr.ja.md`, `lib/rettle/network.rb`, `lib/rettle/task.rb`

本文書は、Rettle ETL フレームワークにおける `Rettle::Message` エンベロープおよびデータカプセル化サブシステムのアーキテクチャおよび設計上の決定事項を記録するものです。

本文書は、Task サブシステム（`docs/task/`）および Network サブシステム（`docs/network/`）に跨がるメッセージ処理の設計決定事項を一元化・集約し、独立した仕様として体系的に定めたものです。

---

## 決定事項サマリー

| 決定領域 | 採用アプローチ | 主な選定理由 |
| :--- | :--- | :--- |
| **委譲パターン** | `SimpleDelegator` による透過的エンベロープ | ボイラープレートを排除し、ペイロードへの直接操作 (`data[:key]`, `data.method`) を維持したままメタデータを透過的に付与できるため。 |
| **出所・来歴追跡** | 多段ホップ追跡 (`from`, `origin`, `hops`, `timestamp`) | Fan-in 時の直前送信元ルーティングに加え、初期生成元、エンドツーエンド遅延計測、および監査トレースを確実に保持できるため。 |
| **取り込みとライフサイクル** | `Task#send` による自動カプセル化と来歴伝播 | タスク実装コードからエンベロープ操作を隠蔽し、生データの自動ラップと中間タスク転送時の `hops`/`from` 自動更新を実現するため。 |
| **メソッド衝突解決** | ラッパーアクセサの優先解決と `data.raw` エスケープ | ペイロード内に同名属性 (`from` 等) が存在してもフレームワークの決定論的動作を保証し、生データへの安全なアクセスを可能にするため。 |
| **シリアライゼーション・IPC** | `:pipe` トランスポート向け標準 `Marshal` 連携 | フレーム化されたシリアライズで委譲関係とメタデータを保持するため。プロセスワーカーは将来設計する。 |

---

## ADR-MSG-001: `SimpleDelegator` による透過的メッセージエンベロープ

### ステータス
承認済み (Accepted)

### コンテキスト
任意の DAG トポロジ（直線パイプライン、Fan-in 合流、Fan-out 分岐、ワーカープール）で構成されるストリーミング ETL パイプラインにおいて、後続タスクは送信元タスク名、出所履歴、タイムスタンプなどの実行コンテキストを必要とします。

データとメタデータをまとめる手法として、以下の3つの選択肢を評価・比較しました：

1. **選択肢 A: 明示的なコンテナエンベロープ (`Message = Struct.new(:data, :from, :metadata)`)**:
   - 後続タスクのブロック内で毎回ペイロードを取り出す記述が必要（例: `task.each_recv { |msg| record = msg.data; id = record[:id] }`）。
   - パイプライン処理全体に膨大なボイラープレートが生じ、生オブジェクトを前提とする既存タスクとの互換性が失われる。
2. **選択肢 B: ペイロードのインプレース書き換え（ペイロード Hash への `_from` や `_meta` の直接埋め込み）**:
   - ドメインペイロードにフレームワーク内部のメタデータが混入する。
   - Hash 以外のペイロード（ドメイン Struct、ActiveRecord モデル、配列、プリミティブ型）で利用できず、キー衝突のリスクが高い。
3. **選択肢 C: `SimpleDelegator` による透過的ラッパー（採用）**:
   - Ruby 標準の `SimpleDelegator` を継承し、メソッドやインデックス操作を内部のペイロードへ透過的にプロキシしつつ、フレームワークのメタデータアクセサ（`.from`, `.origin`, `.hops`, `.timestamp`, `.metadata`, `.raw`）を提供する。

### 決定内容
**選択肢 C: `SimpleDelegator` による透過的ラッパー**を採用します：
* `Rettle::Message < SimpleDelegator` を定義します。
* ラッパーは、すべてのメソッド呼び出し、インデックスアクセス（`[]`, `[]=`）、および Enumerable の挙動を `__getobj__` 経由で内部ペイロードオブジェクトに透過的に委譲します。
* コンシューマタスクは、アンラップのボイラープレートを一切記述することなく、ラップ対象のドメインオブジェクトと同一の方法でメッセージを操作できます。

```ruby
task.each_recv do |data|
  # 直接ペイロードへアクセス（SimpleDelegator 経由でペイロードに委譲）
  record_id = data[:id]
  total     = data.calculate_total

  # 透過的なメタデータアクセス
  sender_task = data.from
  raw_payload = data.raw
end
```

### 結果・影響
* **メリット**:
  * ドメインペイロードデータに対するボイラープレートのない直接アクセスが可能。
  * ドメインオブジェクトを前提とした既存タスクに対してドロップイン互換性を提供。
  * 任意のペイロード型（Hash, Struct, 独自クラスなど）を汎用的にサポート。
* **トレードオフ**:
  * `SimpleDelegator` によるメソッドプロキシのためのわずかな間接参照オーバーヘッド。
  * メソッド名の衝突に対する明確な優先順位ルールが必要（ADR-MSG-004 で解決）。

---

## ADR-MSG-002: 多段ホップ出所・来歴追跡 (`from`, `origin`, `hops`, `timestamp`)

### ステータス
承認済み (Accepted)

### コンテキスト
複雑な ETL の DAG において、直前の送信元タスク（`from`）のみを追跡するだけでは以下のユースケースに対応できません：
1. **Fan-In 合流ルーティング**: 直前に送信したタスク名（`from`）に応じた処理分岐が必要。
2. **エンドツーエンド遅延計測**: 終端の Loader タスクがデータ生成時刻（`timestamp`）を取得し、パイプライン全体の処理所要時間を計測（`Time.now - data.timestamp`）する必要がある。
3. **初期生成元の識別**: 多段パイプライン（例: `extract_orders -> filter -> enrich -> load`）において、中間タスクを通過した後も初期生成タスク（`origin = "extract_orders"`）を特定する必要がある。
4. **監査性とオブザーバビリティ**: 障害診断やログ追跡において、完全な通過経路（`hops = ["extract_orders", "filter", "enrich"]`）を記録し、ボトルネックや変換来歴を追跡可能にする必要がある。

### 決定内容
`Rettle::Message` に以下の構造化メタデータモデルを組み込みます：
* **`from` (`String`)**: メッセージを送信した直前タスクの名前。中間タスクで転送されるたびに更新されます。
* **`origin` (`String`)**: パイプライン内で最初にデータを生成した初期プロデューサタスクの名前。転送されても不変です。
* **`hops` (`Array<String>`)**: メッセージを処理・転送したタスク名の順序付けられた配列。
* **`timestamp` (`Time`)**: パイプライン投入時に記録された初期生成時刻（`Time.now`）。転送されても不変です。
* **`metadata` (`Hash`)**: 任意のアプリケーションヘッダ（トレース ID、パーティションキー、スキーマバージョンなど）を格納する拡張用ハッシュ。
* **`raw` (`Object`)**: ラップされている内部ペイロードオブジェクトそのものを直接返すアクセサ（`__getobj__`）。

### 結果・影響
* **メリット**:
  * 直前タスクの合流ルーティングと長大な DAG の監査の両方に対応する明確な来歴追跡。
  * 外部の APM ライブラリに依存しないパイプライン組み込みのエンドツーエンド遅延計測。
  * 処理段を跨いでも初期情報（`origin`, `hops`, `timestamp`）が確実に保持される。
* **トレードオフ**:
  * 文字列や配列を保持するためのわずかなメモリフットプリントの増加。

---

## ADR-MSG-003: `Task#send` による自動カプセル化と来歴伝播

### ステータス
承認済み (Accepted)

### コンテキスト
タスクブロック内でユーザーが手動で `Rettle::Message.new` をインスタンス化し、`hops` や `origin` 配列を管理しなければならない場合、タスクの実装コードが内部メッセージングプロトコルと強く結合してしまいます。また、ラップし忘れによって後続タスクの `.from` 参照が壊れるリスクが生じます。

### 決定内容
`Task#send` の内部でエンベロープの取り込みおよび転送ライフサイクルを自動化します：
1. **初期取り込み（生成元・生データ）**:
   `task.send(payload)` に `Rettle::Message` ではないオブジェクトが渡された場合、自動的に以下の初期属性で新規 `Rettle::Message` を生成します：
   - `payload`: 渡された生オブジェクト。
   - `from`: `task.name.to_s`
   - `origin`: `task.name.to_s`
   - `hops`: `[task.name.to_s]`
   - `timestamp`: `Time.now`
   - `metadata`: `send(payload, metadata: {...})` で明示的に渡されたメタデータ。
2. **中間転送（Transform タスク）**:
   `task.send(message)` に既存の `Rettle::Message` が渡された場合：
   - 既存の `@origin`, `@timestamp`, `@metadata` をそのまま引き継いだ新しい `Rettle::Message` をインスタンス化します。
   - `@from` を現在のタスク名（`task.name.to_s`）に更新します。
   - `@hops` に現在のタスク名（`task.name.to_s`）を追加します。
3. **明示的なオーバーライド**:
   受信したメッセージを基に全く新しいペイロードを生成して送信する場合でも、オプションを指定して来歴を引き継ぐことが可能です：
   `task.send(transformed_data, origin: data.origin, metadata: data.metadata)`.

```mermaid
sequenceDiagram
    autonumber
    participant E as Extract Task ("extract_users")
    participant CH1 as ネットワークチャネル
    participant T as Transform Task ("mask_pii")
    participant CH2 as ネットワークチャネル
    participant L as Load Task ("load_warehouse")

    E->>CH1: task.send({ id: 1, email: "user@example.com" })
    Note over CH1: Rettle::Message に自動ラップ<br/>from: "extract_users", origin: "extract_users", hops: ["extract_users"]

    CH1->>T: task.each_recv do |data|
    Note over T: data.from == "extract_users"<br/>data[:id] == 1

    T->>CH2: task.send(data)
    Note over CH2: Rettle::Message の来歴を自動更新して転送<br/>from: "mask_pii", origin: "extract_users", hops: ["extract_users", "mask_pii"]

    CH2->>L: task.each_recv do |data|
    Note over L: data.from == "mask_pii"<br/>data.origin == "extract_users"<br/>data.raw を DB にバルクインサート
```

### 結果・影響
* **メリット**:
  * タスク実装を純粋なビジネスロジックに集中でき、エンベロープ構築の定型コードが不要。
  * 開発者の介入なしに信頼性の高い来歴・追跡情報が自動維持される。
* **トレードオフ**:
  * 中間タスクでの各 `task.send` ごとにわずかなオブジェクト生成が発生する。

---

## ADR-MSG-004: メソッド衝突の優先順位と `data.raw` エスケープ

### ステータス
承認済み (Accepted)

### コンテキスト
`Rettle::Message` がアクセサメソッド（`from`, `origin`, `hops`, `timestamp`, `metadata`, `raw`）を定義しているため、ラップされる内部ペイロードオブジェクトにも同名のアクセサやメソッドが存在する場合（例: `from` 属性を持つメールデータや、`timestamp` カラムを持つ DB レコード）、名前の衝突が発生します。

厳格な解決ルールがなければ、呼び出し元が意図せずペイロードフィールドの代わりにフレームワークメタデータを参照してしまったり、その逆の不具合が発生します。

### 決定内容
アクセサの優先順位と安全なエスケープハッチを明確に定めます：
1. **ラッパーアクセサの最優先**:
   - `Rettle::Message` に明示的に定義されたメソッド（`from`, `origin`, `hops`, `timestamp`, `metadata`, `raw`）は、メッセージインスタンス上で直接呼び出された場合に最優先で実行されます。
   - `data.from` は常に送信元タスク名（`String`）を返します。
   - `data.raw` は常にラップされている内部ペイロードオブジェクト（`__getobj__`）を返します。
2. **インデックスアクセスによる安全な属性参照**:
   - Hash 形式のペイロードの場合: `data[:from]` は `[]` 委譲により内部 Hash に正しくアクセスされ、ペイロードの属性値を取得できます。
3. **`data.raw` による曖昧さのないペイロードアクセス**:
   - オブジェクト形式のペイロード（Struct、独自モデル等）の場合: `data.raw.from` を呼ぶことで委譲をバイパスし、ペイロード自身の `.from` メソッドを確実に実行できます。
   - データベースへのバルクインサートや外部バッチエクスポートを行う Loader タスクでは、バッチ API に渡す前に `data.raw` を呼び出してドメインオブジェクトのみを取り出します。

### 結果・影響
* **メリット**:
  * フレームワークインフラの決定論的動作が保証され、任意のドメインデータによってフレームワーク内部動作が破壊されない。
  * エスケープハッチ（`data.raw` または `data[:key]`）により、属性衝突がアプリケーションロジックの障害にならない。
* **トレードオフ**:
  * 衝突するメソッド名を持つ独自ドメインオブジェクトを扱う際、開発者が `data.raw.<method>` を明示的に呼び出す必要がある。

---

## ADR-MSG-005: 標準 `Marshal` シリアライゼーションによる IPC 互換性

### ステータス
承認済み (Accepted)

### コンテキスト
現在のワーカーはスレッドで動作し、`:queue` または `:pipe` を利用できます。パイプのフレーム化はプロセスワーカーを意味せず、プロセス実行の設計は将来の課題です。

メッセージが `:pipe` 経由でプロセス境界を跨ぐ際：
1. 外部の C 拡張やサードパーティのバイナリスキーマを必要とせず、クリーンにバイトストリームへシリアライズできる必要があります。
2. 委譲関係およびすべてのインスタンス変数（`@from`, `@origin`, `@hops`, `@timestamp`, `@metadata`）が、デシリアライズ後も完全に維持される必要があります。

### 決定内容
Ruby 標準の `Marshal` シリアライゼーションを採用・標準化します：
* `Rettle::Message` が継承する `SimpleDelegator` は、Ruby 標準の `Marshal.dump` および `Marshal.load` で完全にサポートされています。
* `Marshal` は、デリゲータインスタンス上のすべてのインスタンス変数と、ラップされたペイロードのオブジェクトグラフを忠実に保持します。
* `type: :pipe` を指定した `Rettle::Network` 経由で送信される際、メッセージはバイナリ長さプレフィックス付き `Marshal` フレーミングによってフレーム化されます（`docs/network/spec.ja.md` 参照）。
* 受信側の子プロセスで復元されたメッセージは、委譲機能およびメタデータが完全に動作する `Rettle::Message` インスタンスとなります。

### 結果・影響
* **メリット**:
  * 外部のシリアライゼーションライブラリへの依存がゼロ。
  * 現在のチャネル方式で一貫したメッセージのシリアライズを提供。
  * シリアライズされたメッセージからオブジェクトを復元可能。
* **トレードオフ**:
  * 宣言型パイプラインのペイロードは、キューのコピーとパイプのフレーム化のため、どちらの方式でもRubyの `Marshal` に対応する必要があります。ファイルディスクリプタやミューテックスなどは送信できません。

---

## 集約されたサブシステム参照

本文書は、以下のドキュメントで参照されているメッセージアーキテクチャと連携・整合しています：
* `docs/prd.ja.md`: コア DSL およびメッセージカプセル化の要件
* `docs/message/prd.ja.md`: メッセージサブシステム詳細要件定義書
* `docs/task/adr.ja.md` (決定 8): タスクレベルでの透過的メッセージラッピング
* `docs/network/adr.ja.md` (ADR-NET-008): チャネルレベルでのメッセージラッピングとシリアライゼーション

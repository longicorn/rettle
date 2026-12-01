# 技術仕様書 (Technical Specification) - Rettle Network サブシステム

[English](spec.md) | [PRD](prd.ja.md) | [ADR](adr.ja.md)

* **ステータス**: Active（バイナリフレーミング、JSON、バッチ化を実装済み）
* **最終更新**: 2026-12-01
* **対象範囲**: `Rettle::Network`（`lib/rettle/network.rb`）およびタスク境界の転送契約（`Task#send`, `Task#each_recv`）

本仕様書は、[ADR](adr.ja.md) で定めた設計判断と実装の間を繋ぐ技術仕様であり、Rettle Network サブシステムの具体的なトランスポート挙動、シリアライズ契約、ワイヤプロトコル、バッチ化ルール、およびエラー仕様を定義する。

---

## 実装状況

`Pipeline#run(serializer: :marshal, batch_size: 1)`が既定です。`serializer: :json`や`batch_size: N`を指定すると、それぞれJSONとバッチ化を利用できます。JSONではペイロードとメタデータにRubyのJSON変換が適用され、型やハッシュのキーが変わる場合があります。送信元情報と時刻は保持されます。送信ワーカーは宛先ごとにバッファを持ち、正常終了時に残りを送信します。シリアライズする方式ではスナップショットを各送信時に作成するため、バッチ化はチャネル操作を減らしますが、項目ごとのシリアライズはなくなりません。pipeは4.2節のバイナリフレーミングを使用し、4.1節は過去の方式です。MessagePackは未実装です。

## 1. ステータス表記

各セクションでは以下を区別して記載する：
* **Baseline（現行）**: 最適化前の挙動。
* **Target（予定）**: 最適化の設計。実装状況は上記を参照。

---

## 2. シリアライズ境界とスナップショット意味論

### 2.1 データの独立性と参照共有
* **宣言的パイプライン（`Task#send` / `Task#each_recv`）**:
  * `:marshal` または `:json` では、`Task#send` で送信されるデータは、送信時点で送信元から論理的に分離される（スナップショット意味論）。
  * これらのシリアライズ方式では、`Task#send` 後に送信元で元オブジェクトを変更しても、また fan-out 先の別コンシューマが受信オブジェクトを変更しても、他のタスクやコンシューマに影響を与えてはならない。
  * `serializer: :none` ではペイロードと入れ子のメタデータの参照を共有し、スナップショットやfan-out先の独立性は保証されない。現在のスレッドベースの `:queue` でのみ使用でき、`:pipe` では使用できない。
* **直接チャネル API（`Rettle::Network#write` / `#read`）**:
  * `:queue` は `Task#send` を介さない直接の `Rettle::Network#write` 呼び出しではメモリ上の参照を渡す。
  * `:pipe` は常にチャネル境界でシリアライズ／デシリアライズを行う。

### 2.2 シリアライザの選択と互換性

`pipeline.run(serializer: :marshal)`が既定です。`pipeline.run(serializer: :json, batch_size: 100)`のようにJSONを明示的に選択できます。`Rettle::TransportCodec`がシリアライザの検証とopt-in時のメッセージ変換を担います。既定のバッチ化しないMarshalには直接処理する経路があります。必要に応じてシリアライザをこのクラスに追加します。未対応の名前は`ArgumentError`になります。

| シリアライザ | ペイロードとメタデータの互換性 |
| --- | --- |
| `:marshal` | Symbol、Time、独自クラスを含むMarshal対応のRubyオブジェクトの型を保持します。独自クラスの定義は送受信側に必要です。IOやProcなど、Marshalが扱えないオブジェクトは送れません。 |
| `:none` | シリアライズせず参照を渡します。`network: :queue`でのみ利用でき、変更は送信元や他の受信先から見える場合があります。呼び出し側がアクセスを同期してください。 |
| `:json` | RubyのJSON変換を使います。ハッシュのキーは文字列になり、Symbolなどの型が変わる場合や、独自オブジェクトが文字列になる場合があります。変換できない値はエラーになります。アプリケーションがこれらの変換を許容できる場合に選択してください。 |

例えば`{ name: :alice }`はJSONでは`{ "name" => "alice" }`として受信されます。送信元情報（`from`、`origin`、`hops`）とメッセージの時刻は別に保持されます。利用者のメタデータにはJSON変換が適用されます。この設定は宣言型パイプラインのメッセージに適用され、`Network`の直接的なキュー操作には適用されません。`:pipe`では、JSONを選択した場合も外側のチャネルフレームにMarshalを使用します。

---

## 3. トランスポート仕様

### 3.1 Queue トランスポート（`type: :queue`）— Baseline
* **プリミティブ**: `Thread::SizedQueue.new(queue_size)`（既定値 `QUEUE_SIZE = 256`）。
* **書き込み（`write(data)`）**:
  * `nil` を拒否する（`ArgumentError`）。
  * `SizedQueue` へプッシュする。キューが `queue_size` 件に達している場合、呼び出しスレッドをブロックする。
* **読み込み（`read`）**:
  * `SizedQueue#pop` の前後で `@cancelled` が `true` の場合、`CancelledError` を送出する。
  * キューがクローズされ残余データがすべて読み出された後は `nil` を返す。
* **クローズ**:
  * `close`: `@channel.close` を呼び出す（残余アイテムを排出した後に `nil` を返す）。
  * `close_reader`: `@cancelled = true` を設定し、`@channel.close` と `@channel.clear` を呼び出して待機中リーダーを即時解除し残余アイテムを破棄する。

### 3.2 Pipe トランスポート（`type: :pipe`）— Baseline
* **プリミティブ**: `IO.pipe`（`@channel[0]` 読込 fd、`@channel[1]` 書込 fd）。
* **並行制御**:
  * `read` は `@read_lock`（`Mutex`）で排他制御する。
  * `write` は `@write_lock`（`Mutex`）で排他制御する。
* **バックプレッシャー**: 下流リーダーの処理が遅い場合、OS カーネルのパイプバッファ上限により書き込みがブロックされる。
* **クローズ**:
  * `close`: 未クローズであれば `@channel[1]`（書込 fd）を閉じる。
  * `close_reader`: `@cancelled = true` を設定し、未クローズであれば `@channel[0]`（読込 fd）を閉じる。

---

## 4. ワイヤプロトコルとフレーミング（`:pipe`）

### 4.1 Baseline: 長さプレフィックス付き Hex エンコード Marshal フレーミング
4.2節の形式に置き換えられた過去の形式：

1. **書き込み手順**:
   * ペイロードのシリアライズ: `mdata = Marshal.dump(data).unpack("h*")[0]`
   * ASCII バイト長ヘッダ＋改行 `<mdata.size>\n` を書き込み、書込 fd を flush する。
   * hex ペイロード `mdata` を書き込み、書込 fd を flush する。
2. **読み込み手順**:
   * `fd.gets` でヘッダ行を読み込む。`nil`（EOF）の場合、`@cancelled` なら `CancelledError` を送出し、そうでなければ読込 fd を閉じて `nil` を返す。
   * ヘッダが `/\A[0-9]+\n\z/` に一致することを検証する（不一致時は `ProtocolError`）。
   * `fd.read(size)` で厳密に `size` バイト読み込む。`nil` または `payload.bytesize != size` の場合は `ProtocolError` を送出する。
   * hex ペイロードが `/\A(?:[0-9a-f]{2})+\z/` に一致することを検証する（不一致時は `ProtocolError`）。
   * `Marshal.load([payload].pack("h*"))` で復元する。`StandardError` 発生時は `ProtocolError` を送出する。
3. **プロトコルエラー時の処理**:
   * `ProtocolError` 発生時は再送出前に即時 `close_reader` を実行する。

### 4.2 Target: バイナリ長さプレフィックス・フレーミング
`:pipe`（および将来のストリームトランスポート）で hex エンコードを廃止する合意済み最適化：

1. **ワイヤ形式**:
   * ASCII 10進ヘッダ＋hex 変換を廃止し、固定長符号なしビッグエンディアン整数（例: `[bytes.bytesize].pack("N")` の 4-byte `uint32`）の直後にシリアライズ済み生バイト列を送信する。
   * `unpack("h*")` / `pack("h*")` の CPU 負荷を排除し、ワイヤ上のペイロードサイズを半減させる。
2. **読み込み手順**:
   * `fd.read(4)` で 4 バイトの長さヘッダを読み込む。フレーム境界での `nil`（EOF）は通常 EOF または `CancelledError` として処理し、4 バイト未満の部分読み込みは `ProtocolError` とする。
   * `size = header.unpack1("N")` で長さを取得し、`fd.read(size)` で厳密に `size` バイト読み込む。
   * 外側のチャネル単位をMarshalで復元する。ペイロード不足や復元失敗時は `ProtocolError` を送出する。内部のパイプラインスナップショットは選択されたシリアライザで復元する。

---

## 5. バッチ化とフラッシュ契約 — Target

`Task#send` / `Task#each_recv` の 1件ずつ扱う API を維持したまま、1件ごとのシリアライズおよびチャネル同期オーバーヘッドを償却する合意済み最適化：

1. **opt-in 設定**:
   * 同期動作および既存テストとの互換性を維持するため、既定値はバッチ化なし（`batch_size = 1` または無効）とする。
   * 利用者はパイプライン実行時に `batch_size: N`（`N > 1`）を指定することで opt-in する。
2. **バッファリングとシリアライズ**:
   * 送信側でプロデューサ／宛先チャネルごとに最大 `batch_size` 件までバッファリングする。
   * `:marshal` または `:json` では各項目を送信時にシリアライズし、`:none` では参照を保持する。バッファが `batch_size` に達した時点で、スナップショットまたは参照の配列を1回のチャネル書き込み（1回の `SizedQueue#push` または1フレームの `:pipe` 書き込み）として転送する。
   * 受信側では各スナップショットをデシリアライズし（参照共有の場合はそのまま渡し）、`Task#each_recv` を通じて1件ずつ `yield` する。
3. **フラッシュとライフサイクル保証**:
   * **正常終了時**: `batch_size` 未満の端数バッファは、プロデューサが参照カウントを解放してチャネルを `close` する前に必ずフラッシュされなければならない。
   * **異常終了時**: 未処理例外発生時は、未送信の端数バッファを破棄し、`close_reader` によって下流コンシューマを即時キャンセルする。
   * **Fan-Out の独立性**: `task.send(data, to: ...)` による宛先指定が混線しないよう、バッファは宛先チャネル単位で分離する。
   * **バックプレッシャーの意味論**: `:queue` において `queue_size` はキュー内の**バッチ数**の上限となるため、実質的な滞留件数は `queue_size * batch_size` に比例する点に留意する。

---

### 5.1 バッチの一括シリアライズ（明示的な選択）

`pipeline.run(batch_size: 100, batch_serialization: true, serializer: :marshal)`を指定すると、送信ワーカーと宛先ごとにメッセージをため、バッチ単位でシリアライズ・復元します。`each_recv`は引き続き1件ずつ渡します。端数は送信ワーカーの正常終了時に送られます。既定の`batch_serialization: false`では、MarshalとJSONは送信時点のスナップショットを維持します。

このオプションではシリアライズまで参照を保持するため、`send`時のスナップショットはありません。利用者は対象のすべての宛先でシリアライズが完了するまで、ペイロードと入れ子のメタデータを変更しないでください。バッチごとの完了通知はないため、送信ワーカーの処理が完了するまで変更しないのが安全です。シリアライズと同時の変更も避けてください。Marshalはバッチ内の共有参照を保持するため、同じ可変オブジェクトを複数回送ると受信した項目間でも共有される場合があります。シリアライズしたfan-out先のバッチはそれぞれ独立して復元されます。`serializer: :none`では配送後も参照が共有され、バッチ化による独立性はありません。シリアライズする方式はqueueとpipeで使え、`:none`は引き続きqueue専用です。

---

## 6. エラー分類 — Baseline

* `ArgumentError`: `write` に `nil` が渡された場合（`nil` は EOF 用予約値）、または `Network.new` に未対応の `type:` が渡された場合に送出。
* `Rettle::Network::ClosedChannelError`（`< Rettle::Error`）: 書込側または読込側が閉じられたチャネルへの `write` 時（`Errno::EPIPE`, `IOError`, `ClosedQueueError`）に送出。
* `Rettle::Network::ProtocolError`（`< Rettle::Error`）: `:pipe` 上でフレームヘッダまたはペイロードの不正・欠損・デシリアライズ失敗が発生した場合に送出。送出前に `close_reader` を実行。
* `Rettle::Network::CancelledError`（`< Rettle::Error`）: `close_reader` によってキャンセルされたチャネルへの `read` 時に送出。

---

## 7. 関連ドキュメント

* [Network サブシステム PRD](prd.ja.md)
* [Network サブシステム ADR](adr.ja.md)
* [Message サブシステム PRD](../message/prd.ja.md)
* [Task サブシステム ADR](../task/adr.ja.md)

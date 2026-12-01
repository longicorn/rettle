# Rettle

[English](README.md)

Rettle は小さく実験的な個人用 ETL フレームワークです。

## インストール

Gemfile に以下を追加します:

```ruby
gem 'rettle', git: 'git@github.com:longicorn/rettle.git', branch: 'master'
```

```shell
$ bundle install
```

## 使い方

### 直列パイプライン

```mermaid
flowchart LR
    source["source: extract"] -->|"1, 2, 3"| double["double: transform, 2 workers"]
    double -->|"2, 4, 6"| collect["collect: load"]
    collect -->|emit| results["collect result"]
```

`Rettle.new`でタスクを定義し、`run`の実行前にグラフを構築・検証します。`to:`を省略すると、定義順で次のタスクに接続します。

```ruby
etl = Rettle.new
etl.task(:extract, 'source', params: { values: [1, 2, 3] }) do |task|
  task.params[:values].each { |value| task.send(value) }
end

etl.task(:transform, 'double', workers: 2) do |task|
  task.each_recv { |message| task.send(message.raw * 2) }
end

collect = etl.task(:load, 'collect') do |task|
  task.each_recv { |message| task.emit(message.raw) }
end
etl.run
collect = collect.values
p collect.sort # => [2, 4, 6]
```

図の矢印はタスク間のメッセージを表します。`source`は`params`の値を1件ずつ送り、`double`の2つのワーカーが受信を競い合うため、各値はどちらか一方で処理されます。ワーカーは値を2倍にして`collect`に送り、`collect`は受信した値をタスクの結果として`emit`します。到着順は実行ごとに変わるため、例では結果をソートしています。

`task.each_recv`は`Rettle::Message`を渡します。ペイロードのメソッドは元のデータに委譲され、`message.from`、`message.origin`、`message.hops`、`message.raw`で送信元や元データを参照できます。

### 送信先の指定

```mermaid
flowchart LR
    source["source: extract"] -->|"2, 4"| even["even: load"]
    source -->|"1, 3"| odd["odd: load"]
    even -->|emit| results["task results"]
    odd -->|emit| results
```

下流のタスクは`to:`で宣言します。`task.send(data, to: 'name')`で送信先を選び、`to:`を省略するとすべての送信先に送ります。複数のタスクから同じタスクを指定すればファンインになります。定義順で最後ではない終端タスクには`to: []`を指定します。

```ruby
etl = Rettle.new
etl.task(:extract, 'source', to: ['even', 'odd']) do |task|
  (1..4).each { |value| task.send(value, to: value.even? ? 'even' : 'odd') }
end
even = etl.task(:load, 'even', to: []) { |task| task.each_recv { |m| task.emit(['even', m.raw]) } }
odd = etl.task(:load, 'odd', to: []) { |task| task.each_recv { |m| task.emit(['odd', m.raw]) } }
etl.run
even = even.values
odd = odd.values
p (even + odd).sort # => [["even", 2], ["even", 4], ["odd", 1], ["odd", 3]]
```

この例では`source`が値ごとに`even`または`odd`を選んで送ります。それぞれのloadタスクはタスク名と受信値の組を結果として`emit`します。`even`の`to: []`は、その次に定義された`odd`への自動接続を防ぎ、`even`を終端にします。

タスクのパラメータはコピーされ、凍結されます。送信メッセージは既定では`Marshal`でコピーするため、ペイロードにはMarshal互換性が必要です。`run(serializer: :json)`を指定するとJSON変換を利用できますが、型やハッシュのキーが変わる場合があります。`run(serializer: :none)`を指定すると、`network: :queue`に限りスナップショットを作らず参照を共有します。変更の同期は利用者が行ってください。`batch_serialization: true`ではバッチをまとめてシリアライズしますが、送信まで参照を保持するため、送信ワーカーの処理完了までデータを変更しないでください。タスクのパラメータと出力結果には引き続きMarshalを使います。詳しくは[シリアライザの互換性](docs/network/spec.ja.md#22-シリアライザの選択と互換性)を参照してください。Rubyブロックは外側の変数や共有状態を参照できます。安全でない共有を避け、必要な同期は作成者が行ってください。`network: :queue`と`network: :pipe`はチャネルの転送方式を選択します。現在のワーカーはスレッドで実行されます。

### 合流: 複数の入力元をまとめる

```mermaid
flowchart LR
    a["orders: extract"] --> merge["collect: load"]
    b["refunds: extract"] --> merge
    merge -->|emit| result["collect result"]
```

複数のタスクに同じ`to:`を指定すると、その送信先で合流します。`collect`は両方からメッセージを受け取り、`message.from`で直前の送信元を判別します。到着順は保証されません。

```ruby
etl = Rettle.new
etl.task(:extract, 'orders', to: 'collect') { |task| task.send({ id: 1 }) }
etl.task(:extract, 'refunds', to: 'collect') { |task| task.send({ id: 2 }) }
collect = etl.task(:load, 'collect') do |task|
  task.each_recv { |message| task.emit([message.from, message[:id]]) }
end
etl.run
collect = collect.values
p collect.sort # => [["orders", 1], ["refunds", 2]]
```

### ワーカープール: 自動的な分配と合流

```mermaid
flowchart LR
    source["extract: 1 worker"] --> input["共有入力"]
    input --> t1["transform worker 1"] & t2["transform worker 2"] & t3["transform worker 3"] & t4["transform worker 4"]
    t1 & t2 & t3 & t4 --> output["共有入力"]
    output --> l1["load worker 1"] & l2["load worker 2"]
    l1 & l2 -->|emit| result["collect result"]
```

`workers:`でタスクのワーカー数を指定します。ワーカーは共有入力から受信を競い合うため、各メッセージは1つのワーカーで処理されます。各ワーカーの出力は、次のタスクの共有入力で自動的に合流します。次の1 → 4 → 2の例では、ワーカーごとの送信先指定や手動の合流処理は不要です。上流の全ワーカーが終了すると、Rettleが下流への入力を閉じます。

```ruby
etl = Rettle.new
etl.task(:extract, 'source', workers: 1) do |task|
  (1..8).each { |value| task.send(value) }
end
etl.task(:transform, 'double', workers: 4) do |task|
  task.each_recv { |message| task.send(message.raw * 2) }
end
collect = etl.task(:load, 'collect', workers: 2) do |task|
  task.each_recv { |message| task.emit(message.raw) }
end
etl.run
collect = collect.values
p collect.sort # => [2, 4, 6, 8, 10, 12, 14, 16]
```

数値の代わりに`workers: :cpu`を指定すると、定義時に利用可能なCPU数をワーカー数に設定します。現在のワーカーはスレッドで動作し、`network: :queue`または`network: :pipe`で転送方式を選べます。

### その他の機能

- **メッセージと送信経路**: `each_recv`はデータのメソッドを委譲する`Rettle::Message`を渡します。`from`、`origin`、`hops`、`raw`やメタデータを参照でき、メッセージの転送時には経路が引き継がれます。
- **検証**: `run`はワーカーの開始前に、タスク名の重複や送信先の欠落、循環、切り離されたグラフを検出します。
- **結果とパラメータ**: `params:`はコピーして凍結された設定を渡し、`etl.task`の返すオブジェクトからそのタスクの出力結果を取得できます。既定では送信値と出力値は`Marshal`に対応している必要があります。
- **監視**: `on_start`、`on_finish`、`on_error`でライフサイクルのコールバックを登録できます。レポーターはワーカーのメトリクスやメッセージの転送時間を集計します。ロガーとレポーターは`run`に渡せます。
- **失敗時の処理**: ワーカーが失敗すると、残りのワーカーを停止して呼び出し元にエラーを伝えます。

Rubyブロックは外部変数を参照できます。可変の共有状態には必要に応じて同期を行ってください。

### タスクの結果

タスクは並行して動作することがあり、外側の変数が共有されるかどうかは実行環境やワーカーの実行方式によって変わります。例えば、スレッドは同じ可変オブジェクトを参照できるため、同期せずに更新すると競合することがあります。一方、別のプロセスでは通常、その更新は共有されません。タスクの結果を受け取るために外側の変数に依存する方法は避け、`task.emit`を使ってください。

`etl.task`はブロックの戻り値ではなく、結果を参照するオブジェクトを返します。タスクは`task.emit`を何度でも呼べます。`etl.run`が全タスクの正常終了を待った後、`result.values`でそのタスクが出力した値を取得できます。複数ワーカーの出力も同じタスクの配列に集まり、出力が1件だけの場合も配列で返ります。出力がなければ空配列となり、ブロックの最後の式は結果に含まれません。

```ruby
etl = Rettle.new
etl.task(:extract, 'source') { |task| (1..3).each { |value| task.send(value) } }
result = etl.task(:transform, 'double', workers: 2) do |task|
  task.each_recv { |message| task.emit(message.raw * 2) }
end
etl.run
p result.values.sort # => [2, 4, 6]
```

結果は実行前・実行中・失敗後には取得できず、再実行すると置き換わります。複数ワーカーからの出力順は保証されません。出力値は`Marshal`でコピーされ、次の実行までメモリに保持されます。下流タスクへデータをストリーミングするには`task.send`を使います。

### タスクのヘルパー

extractタスクではファイルをダウンロードでき、loadタスクでは受信したデータをまとめて処理できます。

```ruby
etl = Rettle.new
etl.task(:extract, 'download') do |task|
  task.download(url: 'https://example.com/data.csv', dir: '/tmp/data').each do |path|
    task.send(path)
  end
end
etl.task(:load, 'save') do |task|
  task.export(size: 1000) { |batch| puts batch }
end
etl.run
```

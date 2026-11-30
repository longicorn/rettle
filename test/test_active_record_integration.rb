# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'stringio'

begin
  require 'active_record'
  require 'sqlite3'
  RETTLE_ACTIVE_RECORD_AVAILABLE = true
rescue LoadError
  RETTLE_ACTIVE_RECORD_AVAILABLE = false
end

class ActiveRecordIntegrationTest < Minitest::Test
  def test_async_reporter_persists_real_sqlite_records
    skip 'ActiveRecord and sqlite3 are optional dependencies' unless RETTLE_ACTIVE_RECORD_AVAILABLE

    Dir.mktmpdir do |dir|
      ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: File.join(dir, 'reports.sqlite3'), pool: 5)
      ActiveRecord::Base.connection.create_table(:rettle_integration_events) do |table|
        table.string :event
        table.string :execution_id
        table.string :status
        table.string :task_name
        table.text :metrics
        table.text :metadata
      end
      model = Class.new(ActiveRecord::Base) do
        self.table_name = 'rettle_integration_events'
        attribute :metrics, :json
        attribute :metadata, :json
      end
      reporter = Rettle::Reporter::ActiveRecordReporter.new(model, async: true, logger: Logger.new(StringIO.new))
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) { |task| task.send(1); task.send(2) }
        @sink = e.task(:load, :sink, workers: 2) { |task| task.each_recv { |message| task.emit(message.raw) } }
      end
      pipeline.run(reporter: reporter, logger: Logger.new(StringIO.new))
      assert_equal [1, 2], @sink.valuess.sort
      assert_equal 1, model.where(event: 'pipeline_finish', status: 'success').count
      metrics = model.find_by!(event: 'task_finish', task_name: 'sink').metrics
      assert_equal 2, metrics.fetch('transit').fetch('count')
      assert_equal 2, metrics.fetch('transit').fetch('sources').fetch('source')
    ensure
      reporter&.close
      ActiveRecord::Base.connection_pool.disconnect!
    end
  end
end

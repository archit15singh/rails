# frozen_string_literal: true
require "active_record"
require "pg"
require "json"
require "securerandom"
raise "wrong tree" unless $LOADED_FEATURES.include?(File.join(Dir.pwd, "activerecord/lib/active_record.rb"))
ActiveRecord::Base.establish_connection(adapter: "postgresql", database: "activerecord_unittest",
  host: ENV.fetch("PGHOST"), port: ENV.fetch("PGPORT"), min_messages: "warning",
  prepared_statements: ENV.fetch("PREPARED", "true") == "true")
class Payment < ActiveRecord::Base
  self.table_name = "commit_probes"
  attr_accessor :fail_before_commit
  before_commit { raise "callback veto" if fail_before_commit }
end
conn = Payment.lease_connection
pg = conn.raw_connection
raise unless pg.exec("SHOW data_directory").getvalue(0, 0) == ENV.fetch("RAILS_TEST_RUN") + "/data"
raise unless pg.exec("SELECT inet_server_addr() IS NULL").getvalue(0, 0).to_s.match?(/^(true|t)$/)
puts "Rails #{ActiveRecord::VERSION::STRING}, pg #{PG::VERSION}, server #{pg.server_version}"
sql = []
notices = []
pg.set_notice_receiver { |result| notices << [result.error_field(PG::PG_DIAG_SQLSTATE), result.error_message.strip] }
listener = ActiveSupport::Notifications.subscribe("sql.active_record") do |*args|
  event = args.last
  command = event[:sql]
  sql << [command, pg.transaction_status, event[:exception]&.first] if %w[COMMIT ROLLBACK BEGIN].include?(command)
end
failures = []
kinds = ARGV.map(&:to_sym)
raise "no cases selected" if kinds.empty?
raise unless (kinds - [:trigger, :deferred_key, :statement, :callback, :explicit, :success]).empty?
kinds.each do |kind|
  conn.execute("DROP TABLE IF EXISTS commit_probes")
  deferred = kind == :deferred_key ? "DEFERRABLE INITIALLY DEFERRED" : ""
  conn.execute("CREATE TEMP TABLE commit_probes (id bigserial primary key, amount integer UNIQUE #{deferred})")
  if kind == :trigger
    conn.execute(<<~SQL)
      CREATE OR REPLACE FUNCTION pg_temp.reject_payment() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          IF NEW.amount = 9 THEN RAISE EXCEPTION 'invalid payment'; END IF;
          RETURN NEW;
        END;
      $$
    SQL
    conn.execute("CREATE CONSTRAINT TRIGGER bad_payment AFTER INSERT ON commit_probes DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION pg_temp.reject_payment()")
  end
  Payment.reset_column_information
  sample = Payment.new(amount: 9)
  rolled = done = 0
  sql.clear
  notices.clear
  err=nil
  body=false
  begin
    Payment.transaction do |tx|
      tx.after_rollback { rolled += 1 }
      tx.after_commit { done += 1 }
      sample.fail_before_commit = true if kind == :callback
      sample.save!
      Payment.create!(amount: 9) if [:deferred_key, :statement].include?(kind)
      body=true
      raise ActiveRecord::Rollback if kind == :explicit
    end
  rescue ActiveRecord::StatementInvalid, RuntimeError => e
    err=e
  end
  puts JSON.generate(test:kind, body_completed:body, sql:sql, notices:notices, error:err&.class&.name,
    cause:err&.cause&.class&.name, rolled_back:rolled, committed:done, new_record:sample.new_record?, persisted:Payment.count)
  raise "wrong failure" unless case kind
    when :trigger then body && err&.cause.is_a?(PG::RaiseException) && err.message.include?("invalid payment")
    when :deferred_key then body && err.is_a?(ActiveRecord::RecordNotUnique)
    when :statement then !body && err.is_a?(ActiveRecord::RecordNotUnique)
    when :callback then body && err&.message=="callback veto"
    else body && err.nil?
    end
  good = kind == :success
  raise "records or callbacks changed" unless [rolled,done,sample.new_record?,Payment.count]==(good ? [0,1,false,1] : [1,0,true,0])
  expected = [:trigger,:deferred_key,:success].include?(kind) ? %w[BEGIN COMMIT] : %w[BEGIN ROLLBACK]
  failures << kind unless sql.map(&:first)==expected && notices.empty?
  raise "pool not idle" unless pg.transaction_status==PG::PQTRANS_IDLE && conn.open_transactions.zero?
  Payment.transaction { Payment.create!(amount: 11) }
  raise "not reusable" unless Payment.exists?(amount: 11)
end
ActiveSupport::Notifications.unsubscribe(listener)
unless failures.empty?
  puts "Unexpected rollback or warning: #{failures.join(', ')}"
  exit 7
end
puts "All controls passed without redundant rollback"


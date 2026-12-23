# frozen_string_literal: true

require 'rails_helper'

# Postgres may plan a claim query with a nested loop that visits every row of good_jobs,
# for example when the table was last analyzed while nearly empty. The locking subquery
# must still run only once.
RSpec.describe 'Advisory lock acquisition' do
  let(:connection) { GoodJob::Job.lease_connection }
  # Leaves nested loops over sequential scans as the only cheap join.
  let(:planner_settings) { %w[enable_hashjoin enable_mergejoin enable_hashagg enable_sort enable_material enable_indexscan enable_indexonlyscan enable_bitmapscan] }

  # Shadows pg_try_advisory_lock to count successful acquisitions. When another session holds
  # the lock, it reports failure only after that session has released it, so later calls succeed.
  before do
    stub_const("TestJob", Class.new(ActiveJob::Base))
    # Outdated statistics: the table has pages but no rows. These few changes don't trigger autovacuum.
    10.times { GoodJob::Job.enqueue(TestJob.new) }
    GoodJob::Job.delete_all
    connection.execute("ANALYZE good_jobs")
    30.times { GoodJob::Job.enqueue(TestJob.new) }

    connection.execute("DROP SCHEMA IF EXISTS lock_counter CASCADE")
    connection.execute("CREATE SCHEMA lock_counter")
    connection.execute("CREATE SEQUENCE lock_counter.acquisitions MINVALUE 0 START 0")
    connection.select_value("SELECT nextval('lock_counter.acquisitions')")
    connection.execute(<<~SQL.squish)
      CREATE FUNCTION lock_counter.pg_try_advisory_lock(key bigint) RETURNS boolean LANGUAGE plpgsql COST 1 AS $$
      BEGIN
        IF pg_catalog.pg_try_advisory_lock(key) THEN
          PERFORM nextval('lock_counter.acquisitions');
          RETURN true;
        END IF;
        PERFORM pg_catalog.pg_advisory_lock(key);
        PERFORM pg_catalog.pg_advisory_unlock(key);
        RETURN false;
      END
      $$
    SQL
    connection.execute("SET search_path = lock_counter, public, pg_catalog")
    planner_settings.each { |setting| connection.execute("SET #{setting} = off") }
  end

  after do
    connection.execute("SELECT pg_advisory_unlock_all()") # so that a failure doesn't affect other specs
    planner_settings.each { |setting| connection.execute("RESET #{setting}") }
    connection.execute("RESET search_path")
    connection.execute("DROP SCHEMA lock_counter CASCADE")
  end

  def acquisitions
    connection.select_value("SELECT last_value FROM lock_counter.acquisitions").to_i
  end

  def owned_locks
    PgLock.count_locks_for(connection)
  end

  [:advisory, :hybrid].each do |strategy|
    describe "#{strategy} strategy" do
      def claim(strategy, &block)
        relation = GoodJob::Job.unfinished.dequeueing_ordered(nil).only_scheduled.limit(1)
        if strategy == :advisory
          relation.with_advisory_lock_claim(select_limit: 1000, &block)
        else
          relation.where(locked_by_id: nil).with_hybrid_lock_claim(locked_by_id: SecureRandom.uuid, locked_at: Time.current, lock_type: :hybrid, &block)
        end
      end

      # More than five executions, so that a prepared statement can switch to a generic plan.
      it 'locks each claimed job exactly once' do
        expected_ids = GoodJob::Job.dequeueing_ordered(nil).limit(8).pluck(:id)

        claimed_ids = Array.new(8) do |index|
          claimed_id = nil
          claim(strategy) do |job|
            claimed_id = job.id
            expect(acquisitions).to eq(index + 1)
            expect(owned_locks).to eq 1
            job.update!(finished_at: Time.current)
          end
          claimed_id
        end

        expect(claimed_ids).to eq expected_ids
        expect(owned_locks).to eq 0
      end

      it 'leaves no lock behind when another session releases a job during the claim' do
        first_job, second_job = GoodJob::Job.dequeueing_ordered(nil).limit(2).to_a
        locked = Concurrent::Event.new

        other_session = rails_promise do
          first_job.advisory_lock do
            locked.set
            wait_until { expect(PgLock.current_database.advisory_lock.where(granted: false).count).to eq 1 }
          end
        end
        locked.wait(5)

        claimed_id = nil
        claim(strategy) { |job| claimed_id = job&.id }
        other_session.value!

        # Hybrid only considers one candidate, so it claims nothing when that job is locked.
        expect(claimed_id).to eq(strategy == :advisory ? second_job.id : nil)
        expect(acquisitions).to eq(strategy == :advisory ? 1 : 0)
        expect(owned_locks).to eq 0
      end
    end
  end

  describe '.advisory_lock' do
    it 'locks each record once, in order, with a larger limit, another column, and a join' do
      GoodJob::Job.order(:id).each_with_index { |job, index| job.update!(concurrency_key: "key-#{index}", priority: -index) }
      relation = GoodJob::Job.joins("INNER JOIN good_jobs AS others ON others.id = good_jobs.id").order(GoodJob::Job.arel_table[:priority].asc).limit(5)
      expected_ids = relation.pluck(:id)

      relation.advisory_lock(column: :concurrency_key) do |records|
        expect(records.map(&:id)).to eq expected_ids
        expect(acquisitions).to eq 5
        expect(owned_locks).to eq 5
      end

      expect(owned_locks).to eq 0
    end
  end
end

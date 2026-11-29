# frozen_string_literal: true

require "concurrent"

# NOTE: fan-in and terminal-state resolution both serialize on a row lock (the
# parent branch, the run) and then read sibling state to decide whether the
# cohort is done. That decision is only correct if the read sees everything
# committed before the lock was granted. Under MySQL's default REPEATABLE READ
# a transaction's plain reads are pinned to the snapshot of its FIRST plain
# read, which the fence performs before it waits on the lock -- so the last
# branch through would check its siblings against a stale snapshot, conclude
# they were still advancing, and skip the fan-in / run resolution forever.
#
# Only meaningful on a concurrent RDBMS. SQLite serializes every write behind
# a single file lock, so the race cannot manifest there -- the examples skip
# unless run against Postgres/MySQL (e.g. `DB=mysql bundle exec rspec
# spec/integration/concurrent_branch_advancement_spec.rb`).
RSpec.describe "Concurrent branch advancement", :no_transaction do
  let(:pipeline_klass) { "MyPipeline" }
  let(:rounds) { 20 }
  # one worker per free pool slot; leave a slot so the main thread can still
  # set up / assert between rounds without starving a worker at the barrier.
  let(:thread_count) { [ActiveRecord::Base.connection_pool.size - 1, 2].max }

  before do
    skip "race is untestable on SQLite (global write lock)" if Ductwork::Record.adapter.match?(/sqlite/i)

    create(:process, :current)
  end

  def create_run(definition)
    pipeline = create(:pipeline, klass: pipeline_klass, status: :in_progress)

    create(
      :run,
      status: :in_progress,
      pipeline: pipeline,
      pipeline_klass: pipeline_klass,
      definition: definition.to_json
    )
  end

  def create_advanceable_branch(run, node:, klass:, parent: nil)
    branch = create(:branch, :in_progress, pipeline_klass:, run:)

    create(:branch_link, parent_branch: parent, child_branch: branch) if parent
    create(:step, :advancing, node:, klass:, branch:, run:)

    branch
  end

  # Every worker rendezvouses at the barrier, then advances branches until
  # there is nothing left to claim. A worker whose advancement rolled back
  # (e.g. a deadlock victim) releases its branch and re-claims it on its own
  # next pass, so the loop always drains the run.
  def advance_concurrently
    # release the main thread's connection so every pool slot is available to
    # the workers -- otherwise a worker blocks on checkout and never reaches
    # the barrier, weakening (or deadlocking) the race.
    ActiveRecord::Base.connection_pool.release_connection

    barrier = Concurrent::CyclicBarrier.new(thread_count)
    threads = Array.new(thread_count) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier.wait(5)
          advance_until_idle
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        e
      end
    end

    threads.map(&:value).grep(Exception).map { |e| "#{e.class}: #{e.message}" }
  end

  def advance_until_idle
    deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 10

    loop do
      result = Ductwork::Branch.with_latest_claimed(pipeline_klass) do |branch, transition, advancement|
        branch.advance!(transition, advancement)
      end

      break if result == :idle
      raise "Timed out advancing branches" if ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) > deadline
    end
  end

  it "resolves the run when its last branches complete concurrently" do
    definition = { nodes: %w[MyStepA.0], edges: { "MyStepA.0" => { klass: "MyStepA" } } }
    anomalies = []

    rounds.times do |round|
      run = create_run(definition)
      thread_count.times { create_advanceable_branch(run, node: "MyStepA.0", klass: "MyStepA") }

      errors = advance_concurrently
      run_status = run.reload.status
      branch_statuses = run.branches.pluck(:status).tally

      next if run_status == "completed" && branch_statuses == { "completed" => thread_count } && errors.empty?

      anomalies << { round: round, run_status: run_status, branch_statuses: branch_statuses, errors: errors.first(3) }
    end

    expect(anomalies).to(
      be_empty,
      "run was not resolved in #{anomalies.size}/#{rounds} round(s): #{anomalies.first(5).inspect}"
    )
  end

  {
    "combine" => { to: %w[MyStepC.2], type: "combine", klass: "MyStepB" },
    "collapse" => { to: %w[MyStepC.2], type: "collapse", klass: "MyStepB", barrier_node: "MyStepA.0" },
  }.each do |type, fan_in_edge|
    it "enqueues the #{type} target exactly once when the last siblings arrive concurrently" do
      definition = {
        nodes: %w[MyStepA.0 MyStepB.1 MyStepC.2],
        edges: {
          "MyStepA.0" => { to: %w[MyStepB.1], type: "expand", klass: "MyStepA" },
          "MyStepB.1" => fan_in_edge,
          "MyStepC.2" => { klass: "MyStepC" },
        },
      }
      anomalies = []

      rounds.times do |round|
        run = create_run(definition)
        parent = create(:branch, :completed, pipeline_klass:, run:)
        create(:step, :completed, node: "MyStepA.0", klass: "MyStepA", branch: parent, run: run)
        thread_count.times do
          create_advanceable_branch(run, node: "MyStepB.1", klass: "MyStepB", parent: parent)
        end

        errors = advance_concurrently
        targets = Ductwork::Step.where(run_id: run.id, node: "MyStepC.2").count
        run_status = run.reload.status

        next if targets == 1 && run_status == "in_progress" && errors.empty?

        anomalies << { round: round, targets: targets, run_status: run_status, errors: errors.first(3) }
      end

      expect(anomalies).to(
        be_empty,
        "#{type} target was not enqueued exactly once in #{anomalies.size}/#{rounds} " \
        "round(s): #{anomalies.first(5).inspect}"
      )
    end
  end
end

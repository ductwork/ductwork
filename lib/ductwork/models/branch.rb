# frozen_string_literal: true

module Ductwork
  class Branch < Ductwork::Record # rubocop:todo Metrics/ClassLength
    belongs_to :run, class_name: "Ductwork::Run"
    has_many :transitions,
             class_name: "Ductwork::Transition",
             foreign_key: "branch_id",
             dependent: :destroy
    has_many :steps,
             class_name: "Ductwork::Step",
             foreign_key: "branch_id",
             dependent: :destroy
    has_many :parent_junctions,
             class_name: "Ductwork::BranchLink",
             foreign_key: "child_branch_id",
             dependent: :destroy
    has_many :child_junctions,
             class_name: "Ductwork::BranchLink",
             foreign_key: "parent_branch_id",
             dependent: :destroy
    has_many :parent_branches, through: :parent_junctions, source: :parent_branch
    has_many :child_branches, through: :child_junctions, source: :child_branch

    validates :last_advanced_at, presence: true
    validates :pipeline_klass, presence: true
    validates :status, presence: true
    validates :started_at, presence: true

    enum :status,
         pending: "pending",
         in_progress: "in_progress",
         waiting: "waiting",
         advancing: "advancing",
         halted: "halted",
         dampened: "dampened",
         completed: "completed"

    enum :halt_reason,
         job_retries_exhausted: "job_retries_exhausted",
         job_crashes_exhausted: "job_crashes_exhausted",
         advancer_crashes_exhausted: "advancer_crashes_exhausted",
         advancer_retries_exhausted: "advancer_retries_exhausted",
         max_fanout_exceeded: "max_fanout_exceeded",
         condition_unmatched: "condition_unmatched",
         transition_invalid: "transition_invalid"

    class TransitionError < StandardError; end

    def self.with_latest_claimed(pipeline_klass)
      branch_claim = Ductwork::BranchClaim.new(pipeline_klass)
      branch = branch_claim.latest

      if branch.present?
        Ductwork::FaultInjection.failpoint(:after_branch_claim)

        yield branch, branch_claim.transition, branch_claim.advancement

        :claimed
      elsif branch_claim.contended?
        :contended
      else
        :idle
      end
    ensure
      advancement = branch_claim.advancement

      if advancement&.persisted? && advancement.completed_at.nil?
        advancement.thread_crashed!(branch_claim.token)
      end
    end

    # NOTE: claim divergence (the reaper released the branch and another advancer
    # reclaimed it) is the expected outcome of a race, not an error, so the fence
    # treats it as such: it logs and returns `false` rather than raising. Every
    # branch/run mutation must run inside the fence. The row is locked for the
    # block's duration, so divergence can only be observed at entry, never
    # mid-block, and nested fences on the same row always hold. Returns `true`
    # when the block ran, `false` when the claim had diverged.
    #
    # NOTE: the fence compares against `@claim_fence_token` (captured in
    # `advance!` before any mutation), NOT the live `claim_token` attribute.
    # `complete!`/`halt!` null the in-memory `claim_token` mid-block; if the
    # surrounding transaction then rolls back (e.g. a deadlock on the run row),
    # the DB restores the real token but the in-memory attribute stays nil.
    # A later fence in the same advancement (the error-recovery path) would then
    # compare the real DB token against `nil`, wrongly conclude the claim
    # diverged, skip recovery, and strand the branch in `advancing`. Anchoring to
    # the captured token still detects a genuine divergence (another advancer
    # reclaimed it => the DB token changed to a value we never held).
    #
    # NOTE: the fence is also where sibling state gets read to decide a fan-in
    # (`collapse`/`combine`) or the run's terminal state, each serialized on a
    # row lock (the parent branch, the run). Those decisions need every plain
    # read to see what was committed before the lock was granted, which is why
    # the outermost fence pins the isolation level on MySQL -- see
    # `claim_fence_transaction_options`.
    def with_claim_fence(&block)
      fence_token = @claim_fence_token || claim_token

      Ductwork::Record.transaction(**claim_fence_transaction_options) do
        if self.class.where(id:).lock.pick(:claim_token) == fence_token
          block.call
          true
        else
          log_claim_diverged
          false
        end
      end
    end

    def advance!(transition, advancement)
      # NOTE: capture the claim token now, while it is guaranteed live, so the
      # fence can survive an in-block mutation + rollback (see `with_claim_fence`)
      @claim_fence_token = claim_token
      step = latest_step
      max_crash = Ductwork.configuration.pipeline_advancer_max_crash

      # NOTE: backstop for a stale claim, checked before anything else because a
      # branch with no advanceable step must be neither routed NOR halted. Every
      # legitimate claim arrives with its latest step in `advancing` (job
      # succeeded, or `revive!`'s re-advance) or `failed` (budgets exhausted);
      # `BranchClaim` re-asserts exactly that in its claiming UPDATE. If we
      # nonetheless hold a branch whose latest step is still running, the
      # previous advancer already handled that step and enqueued the next one --
      # there is nothing to advance and no failure to attribute. A poison branch
      # that keeps crashing the advancer is unaffected: its step stays
      # `advancing` (the crash rolled the transition back), so the crash cap
      # below still fires.
      return release_stale_claim!(transition, advancement, step) unless advanceable_step?(step)

      # NOTE: the crash cap is checked first as the true backstop against a
      # poison branch that repeatedly crashes the advancer process/thread. In a
      # normal failed-step halt no advancer crashes have accrued, so this only
      # fires on a genuine crash loop.
      if advancement.crash_count >= max_crash
        halt_branch_and_resolve_run!(transition, advancement, "advancer_crashes_exhausted")
      elsif step.failed?
        halt_branch_and_resolve_run!(transition, advancement, failed_step_halt_reason(step))
      else
        route_by_edge(transition, advancement)
      end

      # NOTE: this is a no-op unless this advancement just halted the whole run
      run.dispatch_on_halt!
    end

    def complete!
      update!(
        completed_at: Time.current,
        status: "completed",
        claimed_for_advancing_at: nil,
        claim_token: nil,
        last_advanced_at: Time.current
      )

      Ductwork.logger.info(
        msg: "Branch completed",
        branch_id: id,
        role: :pipeline_advancer
      )
    end

    def halt!(halt_reason)
      self.halt_reason = halt_reason

      update!(
        status: "halted",
        claimed_for_advancing_at: nil,
        claim_token: nil,
        last_advanced_at: Time.current
      )

      Ductwork.logger.info(
        msg: "Branch halted",
        branch_id: id,
        role: :pipeline_advancer
      )
    end

    def latest_step
      steps.order(started_at: :desc, id: :desc).limit(1).first
    end

    # NOTE: the default `expected_token` is the token captured in `advance!`, not
    # the live `claim_token` attribute, for the same reason as `with_claim_fence`:
    # `complete!`/`halt!` null the in-memory attribute mid-transition, and after a
    # rollback (e.g. a run-row deadlock) the DB token is restored while the
    # attribute stays nil. Releasing with the stale nil would match zero rows and
    # silently leave the branch stranded in `advancing`. Callers outside an
    # advancement (fresh branch objects, explicit tokens) are unaffected.
    def release!(expected_token = @claim_fence_token || claim_token)
      last_advanced_at = updated_at = Time.current

      Ductwork::Branch
        .where(id: id, claim_token: expected_token, status: :advancing)
        .update_all(
          claimed_for_advancing_at: nil,
          claim_token: nil,
          status: :in_progress,
          last_advanced_at: last_advanced_at,
          updated_at: updated_at
        )
    end

    private

    # NOTE: InnoDB defaults to REPEATABLE READ, where a transaction's plain
    # (non-locking) reads all use the snapshot fixed by its FIRST plain read.
    # Locking reads (`lock.pick`, `lock!`) see the latest committed rows but do
    # not move that snapshot. Inside the fence the first plain read (e.g.
    # `latest_step`) happens before the wait on the parent-branch or run lock,
    # so the sibling check that follows the lock would run against a snapshot
    # older than the lock: two branches finishing together each see the other
    # as still `advancing`, both skip the fan-in / run resolution, and nothing
    # ever re-triggers it. READ COMMITTED takes a fresh snapshot per statement
    # -- the semantics Postgres already gives us and this code is written
    # against -- so a read after a lock sees everything committed before it.
    #
    # Rails cannot change the isolation level of a transaction that is already
    # open (it raises), so a nested fence, or one inside a host transaction,
    # joins at whatever level the outer transaction has.
    def claim_fence_transaction_options
      return {} unless Ductwork::Record.adapter.match?(/mysql|trilogy/)

      joining = Ductwork::Record.connection_pool.with_connection(&:transaction_open?)

      if joining
        {}
      else
        { isolation: :read_committed }
      end
    end

    def advanceable_step?(step)
      step.present? && Ductwork::Step::ADVANCEABLE_STATUSES.include?(step.status)
    end

    # NOTE: close our bookkeeping and hand the branch back untouched. The
    # advancement is closed WITHOUT an `error_klass` on purpose: this is not an
    # advancer failure, and stamping one would burn either the retry budget
    # (`too_many_failed_attempts?`) or the crash budget (`next_crash_count`) and
    # eventually halt a perfectly healthy branch. `release!` restores
    # `in_progress`, so the branch no longer matches the candidate predicate
    # until its running step lands -- no reclaim loop.
    def release_stale_claim!(transition, advancement, step)
      with_claim_fence do
        now = Time.current
        advancement&.update!(completed_at: now)
        transition.update!(completed_at: now)
        release!
      end

      Ductwork.logger.warn(
        msg: "Branch claimed with no step to advance, released",
        branch_id: id,
        step_id: step&.id,
        step_status: step&.status,
        role: :pipeline_advancer
      )
    end

    def log_claim_diverged
      Ductwork.logger.info(
        msg: "Branch claim no longer held",
        branch_id: id,
        pipeline_klass: pipeline_klass
      )
    end

    # NOTE: a failed step exhausted either its error budget (`errored!`) or its
    # crash budget (`crashed!`); both set the step to `failed`, so we read the
    # terminal execution result to report the precise halt reason. yes, another
    # column is prob the better solution here so we don't need to reach in to
    # this data, but the derivation is straightforward, so here we are.
    def failed_step_halt_reason(step)
      if step.terminal_result_type == "process_crashed"
        "job_crashes_exhausted"
      else
        "job_retries_exhausted"
      end
    end

    # NOTE: the unrescued form of the halt, for callers that are ALREADY inside a
    # `with_claim_fence`. Those callers must NOT use the rescuing wrapper below:
    # `Ductwork::Record.transaction` nests by joining (no savepoint), so a rescue
    # here swallows the error without unwinding the caller's still-open outer
    # transaction. The fence would then commit the caller's partial work (a step
    # already flipped to `completed`) alongside a branch the rescue put back to
    # `in_progress` — a branch `find_candidate_branch_id` can never select again
    # (no step in `advancing`/`failed`) and no reaper covers (the advancement was
    # closed). Letting the error propagate instead lets `route_by_edge`'s rescue,
    # which sits outside the fence, roll the whole thing back and retry.
    def halt_branch_and_resolve_run_without_rescue!(transition, advancement, halt_reason)
      now = Time.current
      advancement.update!(completed_at: now)
      transition.update!(completed_at: now)
      halt!(halt_reason)
      run.resolve_terminal_state!
    end

    # NOTE: only for callers outside a claim fence (`advance!`'s direct halts).
    def halt_branch_and_resolve_run!(transition, advancement, halt_reason)
      with_claim_fence do
        halt_branch_and_resolve_run_without_rescue!(transition, advancement, halt_reason)
      end
    rescue StandardError => e
      # NOTE: re-enter the claim fence before mutating branch/advancement state.
      # A non-stale error can be raised above and, before this rescue runs, the
      # reaper could release the branch and another advancer reclaim it (new
      # token). Without the fence this stale advancer would stomp the live claim.
      # A divergence here is benign (another advancer owns the branch now), so we
      # bail rather than let it surface as an advancer crash.
      fenced = with_claim_fence do
        advancement&.update!(
          completed_at: Time.current,
          error_klass: e.class.to_s,
          error_message: e.message,
          error_backtrace: e.backtrace.join("\n")
        )
        release!
      end
      return unless fenced

      Ductwork.logger.error(
        msg: "Branch halt errored",
        branch_id: id,
        error_klass: e.class.to_s,
        error_message: e.message
      )
    end

    def route_by_edge(transition, advancement) # rubocop:todo Metrics
      edge = run.parsed_definition.dig(:edges, latest_step.node)

      if edge.nil? || edge[:to].blank?
        complete_branch_and_pipeline(transition, advancement)
      elsif edge[:type] == "chain"
        chain_branch(edge, transition, advancement)
      elsif edge[:type] == "collapse"
        collapse_branch(edge, transition, advancement)
      elsif edge[:type] == "combine"
        combine_branch(edge, transition, advancement)
      elsif edge[:type] == "converge"
        converge_branch(edge, transition, advancement)
      elsif edge[:type] == "divert"
        divert_branch(edge, transition, advancement)
      elsif edge[:type] == "divide"
        divide_branch(edge, transition, advancement)
      elsif edge[:type] == "expand"
        expand_branch(edge, transition, advancement)
      else
        raise Ductwork::Branch::TransitionError,
              "Invalid transition type `#{edge[:type]}`"
      end
    rescue StandardError => e
      # NOTE: re-enter the claim fence before mutating branch/run terminal state.
      # A non-stale error can be raised above and, before this rescue runs, the
      # reaper could release the branch and another advancer reclaim it (new
      # token). `halt!` is not token-guarded, so without the fence this stale
      # advancer's halt would stomp the live claim and could halt a run another
      # advancer is actively advancing. A divergence here is benign (another
      # advancer owns the branch now), so we bail.
      fenced = with_claim_fence do # rubocop:todo Metrics/BlockLength
        if e.is_a?(Ductwork::Branch::TransitionError) || too_many_failed_attempts?
          latest_step.update!(status: :completed, completed_at: Time.current)

          halt_reason = if e.is_a?(Ductwork::Branch::TransitionError)
                          "transition_invalid"
                        else
                          "advancer_retries_exhausted"
                        end
          now = Time.current
          advancement&.update!(
            completed_at: now,
            error_klass: e.class.to_s,
            error_message: e.message,
            error_backtrace: e.backtrace.join("\n")
          )
          transition.update!(completed_at: now)
          halt!(halt_reason)
          run.resolve_terminal_state!
        else
          # NOTE: since the transaction rolled back from the error the step is
          # back in the `advancing` status so we don't need to set it here.
          advancement&.update!(
            completed_at: Time.current,
            error_klass: e.class.to_s,
            error_message: e.message,
            error_backtrace: e.backtrace.join("\n")
          )
          release!
        end
      end
      return unless fenced

      Ductwork.logger.error(
        msg: "Branch advancement errored",
        branch_id: id,
        error_klass: e.class.to_s,
        error_message: e.message
      )
    end

    def too_many_failed_attempts?
      max = Ductwork.configuration.pipeline_advancer_max_retry
      internal_errors = Ductwork::Advancement::CRASH_ERROR_KLASSES

      # NOTE: crash/abandonment advancements (a process reaped mid-advancement,
      # or a thread killed) are NOT advancer-logic failures and must not consume
      # the retry budget — otherwise a long, legitimately-resuming `expand` /
      # `collapse` fan-out/fan-in (re-claimed once per crash cycle) is falsely
      # halted as `advancer_retries_exhausted`. This mirrors the execution tier,
      # where `crashed!` consumes a separate `crash_count` budget while only
      # `errored!` consumes `retry_count`; crashes are instead capped by
      # `pipeline_advancer_max_crash` (see `advance!`). Only genuine
      # `StandardError`s raised inside the transition logic (which carry their
      # own `error_klass`) count here.
      transitions
        .joins(:advancements)
        .where(in_step_id: latest_step.id)
        .where.not(ductwork_advancements: { error_klass: nil })
        .where.not(ductwork_advancements: { error_klass: internal_errors })
        .count >= max
    end

    def complete_branch_and_pipeline(transition, advancement)
      with_claim_fence do
        latest_step.update!(status: :completed, completed_at: Time.current)
        complete!

        now = Time.current
        advancement.update!(completed_at: now)
        transition.update!(completed_at: now)

        run.resolve_terminal_state!
      end
    end

    def chain_branch(edge, transition, advancement)
      input_arg = Ductwork::Job.find_by(step: latest_step).return_value
      node = edge[:to].sole
      klass = run.parsed_definition.dig(:edges, node, :klass)
      started_at = Ductwork::DatabaseClock.now

      with_claim_fence do
        latest_step.update!(status: :completed, completed_at: Time.current)
        # NOTE: we stay on the same branch for sequential `chain`-ing
        next_step = steps.create!(
          run: run,
          node: node,
          klass: klass,
          status: "in_progress",
          to_transition: "default",
          started_at: started_at
        )
        Ductwork::Job.enqueue(next_step, input_arg)

        now = Time.current
        advancement.update!(completed_at: now)
        transition.update!(completed_at: now)
        release!
      end
    end

    def collapse_branch(edge, transition, advancement) # rubocop:todo Metrics
      parent_branch_id = resolve_fan_in_barrier_branch_id(edge)

      with_claim_fence do # rubocop:todo Metrics/BlockLength
        # NOTE: lock the parent branch rather than the whole pipeline run
        # because at-most we're only coordinating across child branches of the
        # parent (expanding) branch
        Ductwork::Branch.find(parent_branch_id).lock!
        node = latest_step.node
        latest_step.update!(status: :completed, completed_at: Time.current)
        complete!

        # NOTE: make this collapsing branch a direct child of the barrier
        # (expanding) branch. In a bare `expand`->`collapse` it already is one,
        # so this no-ops; with intervening transitions (`divide`/`combine`) or
        # nested expands the sibling lives deeper, and without this link the
        # fan-in could neither count nor wire it.
        ensure_fan_in_cohort_link!(parent_branch_id)

        sibling_ids = collapse_sibling_ids(parent_branch_id, edge, node)

        if fan_in_complete?(parent_branch_id, edge, sibling_ids)
          input_arg = Ductwork::Job
                      .joins(:step)
                      .where(ductwork_steps: { branch_id: sibling_ids, node: node })
                      .map(&:return_value)
          next_node = edge[:to].sole
          klass = run.parsed_definition.dig(:edges, next_node, :klass)
          started_at = Ductwork::DatabaseClock.now
          next_branch = run.branches.create!(
            started_at: started_at,
            status: "in_progress",
            last_advanced_at: started_at,
            pipeline_klass: pipeline_klass
          )

          sibling_ids.each do |sibling_id|
            Ductwork::BranchLink
              .create!(parent_branch_id: sibling_id, child_branch_id: next_branch.id)
          end

          next_step = next_branch.steps.create!(
            run: run,
            branch: next_branch,
            node: next_node,
            klass: klass,
            status: "in_progress",
            to_transition: "collapse",
            started_at: started_at
          )
          Ductwork::Job.enqueue(next_step, input_arg)
        end

        now = Time.current
        advancement.update!(completed_at: now)
        transition.update!(completed_at: now)
        run.resolve_terminal_state!
      end
    end

    # NOTE: the matching `expand`'s node is recorded on the collapse edge as
    # `barrier_node`. The branch that ran it (the expanding branch, whose direct
    # children coordinate the fan-in) is this collapsing branch's nearest
    # ancestor carrying that node, so we walk parent links up to it. The walk is
    # bounded by definition depth and converges across multi-parent `combine`
    # junctions. Legacy definitions without `barrier_node` fall back to the
    # immediate parent, correct only for a bare `expand`->`collapse`.
    def resolve_fan_in_barrier_branch_id(edge)
      barrier_node = edge[:barrier_node]
      return parent_junctions.pick(:parent_branch_id) if barrier_node.blank?

      ids = [id]

      loop do
        match = Ductwork::Step
                .where(run_id: run.id, branch_id: ids, node: Array(barrier_node))
                .pick(:branch_id)
        return match if match

        ids = Ductwork::BranchLink
              .where(child_branch_id: ids)
              .pluck(:parent_branch_id)
              .uniq

        if ids.empty?
          raise Ductwork::Branch::TransitionError,
                "could not resolve fan-in barrier branch for collapse " \
                "(barrier_node=#{barrier_node})"
        end
      end
    end

    def ensure_fan_in_cohort_link!(parent_branch_id)
      return if Ductwork::BranchLink.exists?(
        parent_branch_id: parent_branch_id,
        child_branch_id: id
      )

      Ductwork::BranchLink
        .create!(parent_branch_id: parent_branch_id, child_branch_id: id)
    end

    # NOTE: the barrier branch can carry children that are not collapse siblings
    # (its `expand` children, the collapse target), so scope to children that ran
    # the collapse-source `node`. Legacy definitions (no `barrier_node`) keep the
    # original behavior of treating every child as a sibling.
    def collapse_sibling_ids(parent_branch_id, edge, node)
      links = Ductwork::BranchLink.where(parent_branch_id:)
      return links.pluck(:child_branch_id) if edge[:barrier_node].blank?

      sibling_branch_ids = Ductwork::Step
                           .where(run_id: run.id, node: node)
                           .select(:branch_id)
      links
        .where(child_branch_id: sibling_branch_ids)
        .pluck(:child_branch_id)
    end

    # NOTE: the fan-in fires when every sibling has both ARRIVED and completed.
    # The expected count is the barrier branch's `expand` fan-out width — the
    # children that ran the `expand` target node — which is known up front even
    # though the siblings themselves materialize lazily through the intervening
    # transitions. Without the arrival gate a sibling could fire early, before
    # its peers' chains have reached the collapse, minting duplicate targets.
    def fan_in_complete?(parent_branch_id, edge, sibling_ids)
      all_completed = Ductwork::Branch
                      .where(id: sibling_ids)
                      .where.not(status: :completed)
                      .none?
      return all_completed if edge[:barrier_node].blank?

      expand_target_node = run.parsed_definition.dig(:edges, edge[:barrier_node], :to).sole
      expand_child_ids = Ductwork::Step
                         .where(run_id: run.id, node: expand_target_node)
                         .select(:branch_id)
      expected = Ductwork::BranchLink
                 .where(parent_branch_id:)
                 .where(child_branch_id: expand_child_ids)
                 .count

      sibling_ids.length == expected && all_completed
    end

    def combine_branch(edge, transition, advancement) # rubocop:todo Metrics
      parent_branch_id = parent_junctions.pick(:parent_branch_id)

      with_claim_fence do # rubocop:todo Metrics/BlockLength
        # NOTE: lock the parent branch rather than the whole pipeline run
        # because at-most we're only coordinating across child branches of the
        # parent branch
        Ductwork::Branch.find(parent_branch_id).lock!
        latest_step.update!(status: :completed, completed_at: Time.current)
        complete!

        sibling_ids = Ductwork::BranchLink
                      .where(parent_branch_id:)
                      .pluck(:child_branch_id)
        sibling_branches = Ductwork::Branch.where(id: sibling_ids)
        all_siblings_completed = sibling_branches
                                 .where.not(status: :completed)
                                 .none?

        if all_siblings_completed
          final_step_ids = sibling_branches.map { |b| b.latest_step.id }
          input_arg = Ductwork::Job
                      .where(step_id: final_step_ids)
                      .map(&:return_value)
          next_node = edge[:to].sole
          klass = run.parsed_definition.dig(:edges, next_node, :klass)
          started_at = Ductwork::DatabaseClock.now
          next_branch = run.branches.create!(
            started_at: started_at,
            status: "in_progress",
            last_advanced_at: started_at,
            pipeline_klass: pipeline_klass
          )

          sibling_ids.each do |sibling_id|
            Ductwork::BranchLink
              .create!(parent_branch_id: sibling_id, child_branch_id: next_branch.id)
          end

          next_step = next_branch.steps.create!(
            run: run,
            branch: next_branch,
            node: next_node,
            klass: klass,
            status: "in_progress",
            to_transition: "combine",
            started_at: started_at
          )
          Ductwork::Job.enqueue(next_step, input_arg)
        end

        now = Time.current
        advancement.update!(completed_at: now)
        transition.update!(completed_at: now)
        run.resolve_terminal_state!
      end
    end

    def converge_branch(edge, transition, advancement)
      input_arg = Ductwork::Job.find_by(step: latest_step).return_value
      node = edge[:to].sole
      klass = run.parsed_definition.dig(:edges, node, :klass)
      started_at = Ductwork::DatabaseClock.now

      with_claim_fence do
        latest_step.update!(status: :completed, completed_at: Time.current)
        # NOTE: we stay on the same branch for `converge`-ing
        next_step = steps.create!(
          run: run,
          node: node,
          klass: klass,
          status: "in_progress",
          to_transition: "converge",
          started_at: started_at
        )
        Ductwork::Job.enqueue(next_step, input_arg)

        now = Time.current
        advancement.update!(completed_at: now)
        transition.update!(completed_at: now)
        release!
      end
    end

    def divert_branch(edge, transition, advancement) # rubocop:disable Metrics/AbcSize
      input_arg = Ductwork::Job.find_by(step: latest_step).return_value
      node = edge[:to][input_arg.to_s] || edge[:to]["otherwise"]
      klass = run.parsed_definition.dig(:edges, node, :klass)
      started_at = Ductwork::DatabaseClock.now

      if node.nil?
        with_claim_fence do
          latest_step.update!(status: :completed, completed_at: Time.current)
          halt_branch_and_resolve_run_without_rescue!(
            transition,
            advancement,
            "condition_unmatched"
          )
        end
      else
        with_claim_fence do
          latest_step.update!(status: :completed, completed_at: Time.current)
          next_step = steps.create!(
            run: run,
            node: node,
            klass: klass,
            status: "in_progress",
            to_transition: "divert",
            started_at: started_at
          )
          Ductwork::Job.enqueue(next_step, input_arg)

          now = Time.current
          advancement.update!(completed_at: now)
          transition.update!(completed_at: now)
          release!
        end
      end
    end

    def divide_branch(edge, transition, advancement) # rubocop:todo Metrics
      started_at = Ductwork::DatabaseClock.now
      input_arg = Ductwork::Job.find_by(step: latest_step).return_value
      too_many = edge[:to].tally.any? do |to_klass, count|
        depth = Ductwork
                .configuration
                .steps_max_depth(pipeline: pipeline_klass, step: to_klass)

        depth != -1 && count > depth
      end

      if too_many
        with_claim_fence do
          latest_step.update!(status: :completed, completed_at: Time.current)
          halt_branch_and_resolve_run_without_rescue!(
            transition,
            advancement,
            "max_fanout_exceeded"
          )
        end
      else
        with_claim_fence do
          latest_step.update!(status: :completed, completed_at: Time.current)
          complete!
          edge[:to].each do |to|
            klass = run.parsed_definition.dig(:edges, to, :klass)
            branch = run.branches.create!(
              started_at: started_at,
              status: "in_progress",
              last_advanced_at: started_at,
              pipeline_klass: pipeline_klass
            )

            BranchLink.create!(parent_branch: self, child_branch: branch)
            next_step = branch.steps.create!(
              run: run,
              node: to,
              klass: klass,
              status: "in_progress",
              to_transition: "divide",
              started_at: started_at
            )
            Ductwork::Job.enqueue(next_step, input_arg)
          end

          now = Time.current
          advancement.update!(completed_at: now)
          transition.update!(completed_at: now)
        end
      end
    end

    def expand_branch(edge, transition, advancement)
      next_klass = run.parsed_definition.dig(:edges, edge[:to].sole, :klass)
      return_value = Ductwork::Job.find_by(step: latest_step).return_value
      max_depth = Ductwork.configuration.steps_max_depth(
        pipeline: pipeline_klass,
        step: next_klass
      )

      if max_depth != -1 && return_value.count > max_depth
        with_claim_fence do
          latest_step.update!(status: :completed, completed_at: Time.current)
          halt_branch_and_resolve_run_without_rescue!(
            transition,
            advancement,
            "max_fanout_exceeded"
          )
        end
      elsif return_value.none?
        complete_branch_and_pipeline(transition, advancement)
      else
        bulk_create_steps_and_jobs(edge:, return_value:, transition:, advancement:)
      end
    end

    def bulk_create_steps_and_jobs(edge:, return_value:, transition:, advancement:) # rubocop:todo Metrics
      node = edge[:to].sole
      next_klass = run.parsed_definition.dig(:edges, node, :klass)
      now = Ductwork::DatabaseClock.now

      with_claim_fence do # rubocop:todo Metrics/BlockLength
        latest_step.update!(status: :completed, completed_at: Time.current)
        complete!

        Array(return_value).each_slice(1_000).each do |batch| # rubocop:todo Metrics/BlockLength
          branch_rows = []
          branch_junction_rows = []
          step_rows = []
          job_rows = []
          execution_rows = []
          availability_rows = []

          batch.each do |value| # rubocop:todo Metrics/BlockLength
            branch_id = SecureRandom.uuid_v7
            branch_junction_id = SecureRandom.uuid_v7
            step_id = SecureRandom.uuid_v7
            job_id = SecureRandom.uuid_v7
            execution_id = SecureRandom.uuid_v7
            availability_id = SecureRandom.uuid_v7

            branch_rows << {
              id: branch_id,
              run_id: run.id,
              pipeline_klass: pipeline_klass,
              status: "in_progress",
              started_at: now,
              last_advanced_at: now,
              created_at: now,
              updated_at: now,
            }
            branch_junction_rows << {
              id: branch_junction_id,
              parent_branch_id: id,
              child_branch_id: branch_id,
              created_at: now,
              updated_at: now,
            }
            step_rows << {
              id: step_id,
              run_id: run.id,
              branch_id: branch_id,
              node: node,
              klass: next_klass,
              status: "in_progress",
              to_transition: "expand",
              started_at: now,
              created_at: now,
              updated_at: now,
            }
            job_rows << {
              id: job_id,
              step_id: step_id,
              input_args: JSON.dump({ args: [value] }),
              klass: next_klass,
              started_at: now,
              created_at: now,
              updated_at: now,
            }
            execution_rows << {
              id: execution_id,
              job_id: job_id,
              retry_count: 0,
              crash_count: 0,
              started_at: now,
              created_at: now,
              updated_at: now,
            }
            availability_rows << {
              id: availability_id,
              execution_id: execution_id,
              pipeline_klass: pipeline_klass,
              started_at: now,
              created_at: now,
              updated_at: now,
            }
          end

          Ductwork::Branch.insert_all!(branch_rows)
          Ductwork::BranchLink.insert_all!(branch_junction_rows)
          Ductwork::Step.insert_all!(step_rows)
          Ductwork::Job.insert_all!(job_rows)
          Ductwork::Execution.insert_all!(execution_rows)
          Ductwork::Availability.insert_all!(availability_rows)

          Ductwork.logger.info(
            msg: "Job batch enqueued",
            count: batch.count,
            job_klass: next_klass
          )
        end

        now = Time.current
        advancement.update!(completed_at: now)
        transition.update!(completed_at: now)
      end
    end
  end
end

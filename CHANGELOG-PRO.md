# Ductwork Pro Changelog

## [1.2.0]

- feat: add concurrency and rate limiting. Name a shared resource on any transition with `limit_by:` and set its limits under `job_worker.limits` in the configuration file - `concurrency`, `rate` (one entry or a list, each with `limit`, `per` and an optional `burst`) or both. Every step that shares a key draws from the same pool, enforced at claim time across every worker process and host
- feat: pick the lane with the oldest claimable work on each job worker poll - unkeyed work and every limit key compete in one ordering, a key at its concurrency limit or blocked on its rate is passed over instead of walked past, and a keyed claim refused after the snapshot was read falls through to unkeyed work
- feat: raise at worker boot when a `limit_by` key has no entry under `job_worker.limits`, when an entry declares neither `concurrency` nor `rate`, or when two rate entries share a period after redundant ones are dropped - a referenced key with no usable entry would otherwise be silently unlimited. A configured key with no `limit_by` reference logs a warning
- feat: add `Ductwork::Pro.validate!`, which loads the pipeline definitions and runs the same `limit_by` key checks - callable from a test suite, and run at worker boot via the CLI on `start`
- feat: add migrations for the `ductwork_limits` and `ductwork_limit_buckets` tables and a nullable `limit_key` on `ductwork_availabilities` and `ductwork_executions`, with an index on executions for deriving the concurrency count, built online so it does not block writes on an existing table
- feat: narrow the availability claim index to unkeyed work and add a keyed claim index, so a saturated limit key is excluded from the access path instead of walked past
- feat: create a `ductwork_limits` row per configured key and a `ductwork_limit_buckets` row per rate entry once per boot, before the supervisor forks. Creates only - `tokens`, `last_refilled_at` and `blocked_until` are live state a restarting host must not reset - so a whole fleet booting at once races safely
- feat: raise at worker boot when the `limit_key` columns are missing, naming them and the generator to run - an upgraded install that skipped the migrations would otherwise fail on every claim and enqueue
- fix: skip Pro migrations that already exist when the install generator is run again - an existing migration that had been edited or reformatted aborted the generator before it created the new ones
- fix: halt a `collapse` target that never became runnable when its firing branch halts mid fan-in
- fix: revive a never-run `collapse` target as `in_progress` and re-enqueue failed payload-fed steps from their input payloads
- fix: resolve the run when an `expand`'s final transaction is complete
- fix: write an eager `expand`'s fan-in barrier counters in the same transaction as `commit_success!`
- fix: guard `Execution#timed_out!` with the same `completed_at` compare-and-set as `succeeded!`, `errored!` and `crashed!`
- fix: write `ductwork_branch_links` with `upsert_all` instead of an `insert_all` conflict-skip
- fix: replace usages of `ActiveRecord::Base.connection` with `Ductwork::Record.adapter` and similar
- chore: bump dependency on `ductwork` to v1.5.0
- chore: require Ruby 3.3 or newer, matching `ductwork` v1.5.0
- chore: point the gem's documentation link at the Pro getting started page

## [1.1.2]

- fix: remove unnecessary setting of configuration object during class-level evaluation - this catches up with OSS changes
- fix: pass extra step id argument when instantiating steps during execution - this catches up with current OSS changes

## [1.1.1]

- fix: use `Ductwork::DatabaseClock` instead of `Time.current` for every `started_at` Pro stamps, mirroring the OSS fix
- fix: evaluate the step-timeout deadline in the database (`DatabaseClock.ago_sql`) instead of subtracting `attempt.started_at` from the worker's `Time.current`, so an NTP correction mid-job cannot stretch or collapse a step's timeout
- fix: temporarily handle multiple return types from `Branch.with_latest_claimed` - this is a result of changes in OSS from v1.1.0 and v1.1.1
- fix: log the claimed job/branch of a dead thread before the restart clears it
- fix: add rubocop cop for ensuring `updated_at` is updated (copied from OSS)
- fix: explicitly set `updated_at` for queries that update the record directly
- fix: mirror OSS `halt_branch_and_resolve_run_without_rescue!` implementation
- fix: walk the `collapse` fan-in with an explicit keyset scan so each batch is one indexed range seek, instead of a per-batch subquery plus a second `in_batches` query that re-ran the whole scope
- fix: don't use `unique_by` argument for `insert_all` for mysql and trilogy database adapters

## [1.1.0]

- chore: update CLI banner to match OSS

## [1.0.0]

- chore: add multiple database adapters to CI test matrix
- fix: inspect `in_batches` parameters for passing `cursor` option
- fix: only use cursor options for ActiveRecord versions that support it
- chore: wire payloads to jobs without instantiating whole model objects
- fix: avoid race condition of `nil`-ing out `execution` on job worker
- fix: no longer strand `combine`/`collapse` branches in `advancing` when a run-row deadlock rolls back a transition that had already completed the branch (via the shared OSS claim-fence fix); previously the run stalled until the advancer process was reaped
- fix: lock the run `FOR NO KEY UPDATE` on Postgres in `resolve_terminal_state!` to avoid the run-row deadlock between concurrent `combine`/`collapse` transitions
- fix: resolve the `collapse` fan-in barrier via `barrier_node` so intermediate `divide`/`combine`/`chain` transitions and nested expands no longer create duplicate collapse targets
- feat: record the matching `expand` node as `barrier_node` on `collapse` edges in the pipeline definition
- fix: lower payload enveloped value limit to ~1GB
- fix: print banner on boot
- fix: avoid per-batch sort when wiring large collapse fan-ins
- fix: remove unnecessary ordering so existing index is hit
- fix: add index to support a keyset `ORDER BY` query for payloads
- feat: stream large collapse fan-ins via lazy input payloads
- feat: stream large expand fan-outs via lazy output payloads
- fix: make changes to reach parity with OSS
- fix: use existing count attribute on branch instead of `COUNT` query
- fix: create composite index for the collapse fan-in read
- chore: do not instantiate full payload activerecord models
- fix: insert payload records in batches of 1_000
- fix: harden the kill-and-restart path against thread hangs
- chore: move configurable pipeline advancer thread pool to the OSS gem
- fix: replace unnecessary lock with atomic, conditional increment
- chore: add advancement integration durability tests
- feat: make `collapse` interruptible, resumeable, and recoverable
- feat: track `collapse` fan-in with counters on `ductwork_branches`
- perf: collapse fan-in via atomic counter instead of scanning siblings
- feat: read `ductwork_payloads` records when executing jobs
- feat: set `ductwork_payloads.to_job_id` when advancing a branch via `collapse`
- feat: set `ductwork_payloads.to_job_id` when advancing a branch via `expand`
- fix: associate `ductwork_payloads` with `ductwork_executions` for origination
- feat: set `ductwork_payloads.to_job_id` when resuming a `dampen`-ed pipeline run
- feat: set `ductwork_payloads.to_job_id` when advancing a branch via `converge`
- feat: set `ductwork_payloads.to_job_id` when advancing a branch via `divide`
- feat: set `ductwork_payloads.to_job_id` when advancing a branch via `divert`
- feat: set `ductwork_payloads.to_job_id` when advancing a branch via `combine`
- feat: set `ductwork_payloads.to_job_id` when advancing a branch via `chain`
- fix: add `position` column to `ductwork_payloads` table
- feat: store step output payloads in `ductwork_payloads` records
- feat: support all OSS v1.0 changes
- fix: release branch in `Ductwork::Pro::Run#resume!`
- fix: set status for pipeline, run, and branch when resuming
- feat: add back dampening during advancement
- feat: respect delay in definition when advancing branches
- fix: properly release branch when execution times out
- fix: call methods on `branch` in pipeline advancer
- fix: use correct associations in `JobWorker#timed_out?`
- fix: do not advance pipeline on job timeouts
- feat: move dampening and resuming to `Run` with a top-level `Pipeline#resume!`
- fix: properly report metrics when pipeline run completes or halts
- fix: create `runs` and `branches` records when triggering pipeline
- chore: change `dampers` association to `runs` instead of `pipelines`
- chore: regenerate spec migrations to pick up `ductwork` v1.0.0 changes

## [0.8.0]

- feat: support delay and timeout arguments for `divert` and `converge` transitions - this is the last of adding support for the new transitions
- fix: wrap code with rails app executor
- feat: support `divert` and `converge` transitions in pipeline advancement

## [0.7.0]

- feat: allow for passing an argument when resuming a pipeline - this will replace passing the previous step's output payload as the input arguments to the next step

## [0.6.0]

- feat: introduce `dampen` transition - this is the first iteration of the human-in-the-loop feature
- fix: bump `ductwork` dependency to v0.25.0
- fix: bump `ductwork` dependency to v0.24.0
- fix: bump `ductwork` dependency to v0.23.0 and set pipeline klass when creating availabilities
- feat: add optional `to` keyword argument to `chain` transition - this makes the DSL a bit more aligned

## [0.5.0]

- feat: enqueue jobs in batches when expanding and support starting delays

## [0.4.0]

- feat: release pipeline or job claim if not finished by shutdown timeout - this is basically the same as what happens when a step times out except we don't restart the thread because we're shutting down
- fix: move logging to correct location
- fix: correctly wrap all queries in transaction

## [0.3.0]

- feat: extract thread health check logic into class and use in pipeline advancer runner, job worker runner, and thread supervisor
- feat: correctly detect and restart timed out jobs and stuck threads when checking job worker health
- feat: override `PipelineAdvancerRunner#start_pipeline_advancers` to create multiple pipeline advancers based on configuration
- feat: create `ThreadSupervisor` and use in `ThreadSupervisorRunner` - in coming commits we will override `ThreadSupervisor#check_thread_health` to include Pro-specific features
- feat: override methods to launch thread or process supervisor runners
- feat: create `ThreadSupervisorRunner` - this is like `Processes::ThreadSupervisorRunner` except that it creates a pool of pipeline advancers based on configuration
- feat: rename `SupervisorRunner` to `ProcessSupervisorRunner` and override "runner" methods - this is the first in a series of commits that will align Pro with the new process organization in the open-source gem

## [0.2.0]

- chore: remove ruby v3.2.9 from CI testing matrix - support is ending in March '26 but it's being removed now to better support edge rails
- feat: loosen rails version constraint to allow rails edge
- feat: respect "role" configuration by using new process launcher class to insert pro-specific process runners

## [0.1.0]

- Initial release

# frozen_string_literal: true

RSpec.describe Ductwork::Step do
  describe "validations" do
    let(:node) { "MyStep.0" }
    let(:klass) { "MyStep" }
    let(:status) { "in_progress" }
    let(:to_transition) { :expand }
    let(:run) { build(:run) }
    let(:branch) { build(:branch, run:) }

    it "is invalid if the `node` is not present" do
      step = described_class.new(run:, branch:, klass:, status:, to_transition:)

      expect(step).not_to be_valid
      expect(step.errors.full_messages).to eq(["Node can't be blank"])
    end

    it "is invalid if the `klass` is not present" do
      step = described_class.new(run:, branch:, node:, status:, to_transition:)

      expect(step).not_to be_valid
      expect(step.errors.full_messages).to eq(["Klass can't be blank"])
    end

    it "is invalid if the `status` is not present" do
      step = described_class.new(run:, branch:, node:, klass:, to_transition:)

      expect(step).not_to be_valid
      expect(step.errors.full_messages).to eq(["Status can't be blank"])
    end

    it "is invalid if the `to_transition` is not present" do
      step = described_class.new(run:, branch:, node:, klass:, status:)

      expect(step).not_to be_valid
      expect(step.errors.full_messages).to eq(["To transition can't be blank"])
    end

    it "is valid otherwise" do
      step = described_class.new(run:, branch:, node:, klass:, status:, to_transition:)

      expect(step).to be_valid
    end
  end

  describe ".build_for_execution" do
    it "returns an instantiated instance of step" do
      step = described_class.build_for_execution(spy, spy)

      expect(step).to be_a(described_class)
    end

    it "sets the run id instance variable" do
      run_id = 1

      step = described_class.build_for_execution(run_id, 2)

      expect(step.instance_variable_get(:@run_id)).to eq(run_id)
    end

    it "sets the idempotency key instance variable" do
      idempotency_key = 2

      step = described_class.build_for_execution(1, idempotency_key)

      expect(step.instance_variable_get(:@idempotency_key)).to eq(idempotency_key)
    end

    it "forwards the remaining arguments to the user defined initializer" do
      step = MyFirstStep.build_for_execution(1, 2, "input_arg")

      expect(step).to be_a(MyFirstStep)
    end
  end

  describe "#run_id" do
    let(:run_id) { SecureRandom.uuid_v7 }

    it "returns the value of the instance variable" do
      step = described_class.new
      step.instance_variable_set(:@run_id, run_id)

      expect(step.run_id).to eq(run_id)
    end

    it "calls super otherwise" do
      step = described_class.new(run_id:)

      expect(step.run_id).to eq(run_id)
    end
  end

  describe "#idempotency_key" do
    let(:idempotency_key) { SecureRandom.uuid_v7 }

    it "returns the value of the instance variable" do
      step = described_class.new
      step.instance_variable_set(:@idempotency_key, idempotency_key)

      expect(step.idempotency_key).to eq(idempotency_key)
    end

    it "returns the id otherwise" do
      step = create(:step)

      expect(step.idempotency_key).to eq(step.id)
    end

    it "does not raise for a user defined step that never calls super" do
      step = MyFirstStep.build_for_execution(
        SecureRandom.uuid_v7,
        idempotency_key,
        "input_arg"
      )

      expect(step.instance_variable_get(:@attributes)).to be_nil
      expect(step.idempotency_key).to eq(idempotency_key)
    end
  end

  describe "#context" do
    let(:run) { build_stubbed(:run) }

    it "returns the context object" do
      ctx = described_class.new(run:).context

      expect(ctx).to be_a(Ductwork::Context)
    end
  end

  describe "#terminal_result_type" do
    subject(:step) { create(:step) }

    let(:job) { create(:job, step:) }

    it "returns nil when the step has no job" do
      expect(step.terminal_result_type).to be_nil
    end

    it "returns nil when no execution has a result" do
      create(:execution, job:)

      expect(step.terminal_result_type).to be_nil
    end

    it "returns the most recent execution's result type" do
      old_execution = create(:execution, job: job, created_at: 1.hour.ago)
      create(:result, execution: old_execution, result_type: "failure")
      new_execution = create(:execution, job: job, created_at: 1.minute.ago)
      create(:result, execution: new_execution, result_type: "process_crashed")

      expect(step.terminal_result_type).to eq("process_crashed")
    end
  end
end

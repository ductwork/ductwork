# frozen_string_literal: true

RSpec.describe Ductwork::Transition do
  describe "validations" do
    let(:branch) { build(:branch) }
    let(:in_step) { build(:step, branch:) }
    let(:started_at) { Time.current }

    it "is invalid if started_at is blank" do
      transition = described_class.new(branch:, in_step:)

      expect(transition).not_to be_valid
      expect(transition.errors.full_messages.sole).to eq("Started at can't be blank")
    end

    it "is valid otherwise" do
      transition = described_class.new(branch:, in_step:, started_at:)

      expect(transition).to be_valid
    end
  end
end

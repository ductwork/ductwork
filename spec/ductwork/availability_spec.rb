# frozen_string_literal: true

RSpec.describe Ductwork::Availability do
  describe "validations" do
    let(:execution) { build(:execution) }
    let(:started_at) { Time.current }
    let(:pipeline_klass) { "MyPipeline" }

    it "is invalid when started_at is blank" do
      availability = described_class.new(execution:, pipeline_klass:)

      expect(availability).not_to be_valid
      expect(availability.errors.full_messages.sole).to eq("Started at can't be blank")
    end

    it "is invalid when the pipeline klass is blank" do
      availability = described_class.new(execution:, started_at:)

      expect(availability).not_to be_valid
      expect(availability.errors.full_messages.sole).to eq("Pipeline klass can't be blank")
    end

    it "is valid otherwise" do
      availability = described_class.new(execution:, pipeline_klass:, started_at:)

      expect(availability).to be_valid
    end
  end
end

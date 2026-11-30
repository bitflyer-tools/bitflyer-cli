# frozen_string_literal: true

require 'spec_helper'

describe Bitflyer::Cli::StopSubmission, :stop_state do
  subject(:submission) { described_class.new('api-key', { side: 'SELL', trigger_price: 995_000, size: 0.2 }) }

  it 'uses the same primary record and lock slot when the trigger price and size change' do
    replacement = described_class.new('api-key', { side: 'SELL', trigger_price: 994_000, size: 0.1 })
    submission.synchronize {}
    lock_files = Dir.children(File.dirname(submission.path))

    replacement.synchronize {}

    expect(replacement.path).to eq(submission.path)
    expect(lock_files).to contain_exactly(/\Aslot-\d+\.lock\z/)
    expect(Dir.children(File.dirname(replacement.path))).to eq(lock_files)
  end

  ['unverified', 'JRF20180101-000000-000001', 'completed:JRF20180101-000000-000001'].each do |value|
    it "reads an existing #{value.inspect} record" do
      File.write(submission.path, value)

      expect(submission.pending).to eq([value.delete_prefix('completed:'), nil, value.start_with?('completed:')])
    end
  end
end

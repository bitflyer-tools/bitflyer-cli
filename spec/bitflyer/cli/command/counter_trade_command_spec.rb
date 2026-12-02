require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'timeout'

describe 'Loading the counter trade command on its own' do
  it 'submits an order for an open position without loading another command' do
    script = <<~'RUBY'
      require 'bitflyer/cli/command/counter_trade_command'

      client = Object.new
      def client.positions
        [{ 'side' => 'BUY', 'price' => 1_000_000, 'size' => 0.1 }]
      end

      def client.parent_orders(**)
        []
      end

      def client.send_child_order(product_code:, child_order_type:, side:, size:)
        Bitflyer::Cli::PersistentHTTPClient::PostResponse.new(200, { 'child_order_acceptance_id' => 'accepted' })
      end

      def client.close
        puts 'Client closed'
      end

      Bitflyer::Cli::PersistentHTTPClient.define_singleton_method(:new) { |*, **| client }
      command = CounterTradeCommand.new
      command.run

      other_commands = $LOADED_FEATURES.grep(%r{/bitflyer/cli/command/(?!counter_trade_command\.rb\z)})
      abort "Loaded other commands: #{other_commands.join(', ')}" unless other_commands.empty?
    RUBY

    lib = File.expand_path('../../../../lib', __dir__)
    stdout, stderr, status = Dir.mktmpdir do |directory|
      env = { 'XDG_STATE_HOME' => File.realpath(directory), 'BITFLYER_API_KEY' => 'key', 'BITFLYER_API_SECRET' => 'secret' }
      Open3.capture3(env, RbConfig.ruby, '-I', lib, '-e', script)
    end

    expect(status.success?).to be(true), stdout + stderr
    expect(stdout).to eq("Clear position SELL / 0.1\nClient closed\n")
  end
end

describe CounterTradeCommand, :stop_state do
  subject(:run_command) { described_class.new.run }

  let!(:private_client) { stub_persistent_client }
  let(:http_status) { 200 }
  let(:accepted) { { 'child_order_acceptance_id' => 'JRF20180101-000000-000001' } }

  before do
    stub_responses(private_client, positions: positions, parent_orders: [], send_child_order: Bitflyer::Cli::PersistentHTTPClient::PostResponse.new(http_status, accepted))
  end

  include_examples 'rejects malformed position snapshots', :send_child_order
  include_examples 'rejects unrepresentable order sizes', :send_child_order

  context 'when the position lookup is rejected' do
    let(:positions) { { 'status' => -200, 'error_message' => 'Invalid API key' } }

    it 'reports the API error without constructing a position or sending an order' do
      expect(Position).not_to receive(:new)
      expect { described_class.new.run }
        .to raise_error(HasHTTPClient::PositionLookupFailed, /Failed to look up positions:.*-200.*Invalid API key/)
      expect(private_client).not_to have_received(:send_child_order)
    end
  end

  context 'when a communication error interrupts the position lookup' do
    let(:positions) { [] }

    it 'reports a clean error instead of crashing' do
      allow(private_client).to receive(:positions).and_raise(SocketError, 'getaddrinfo failed')
      expect(Position).not_to receive(:new)

      expect { described_class.new.run }
        .to raise_error(HasHTTPClient::PositionLookupFailed, /Failed to look up positions:.*getaddrinfo failed/)
      expect(private_client).not_to have_received(:send_child_order)
    end
  end

  context 'with no positions' do
    let(:positions) { [] }

    it 'prints a message without submitting an order' do
      expect { described_class.new.run }.to output("You don't have any position now.\n").to_stdout
      expect(private_client).not_to have_received(:send_child_order)
    end
  end

  context 'with a flat net position' do
    let(:positions) do
      [position(side: 'BUY', price: 1_000_000, size: 0.1), position(side: 'SELL', price: 1_100_000, size: 0.1)]
    end

    it 'reports the flat net position without submitting an order' do
      expect { described_class.new.run }.to output("Your net position is already flat.\n").to_stdout
      expect(private_client).not_to have_received(:send_child_order)
    end
  end

  context 'with a long position' do
    let(:positions) do
      [position(side: 'BUY', price: 1_000_000, size: 0.1), position(side: 'BUY', price: 1_000_000, size: 0.2)]
    end

    include_examples 'rejects unsafe submission state', Bitflyer::Cli::CounterTradeSubmission, :send_child_order do
      def run_submission_command
        described_class.new.run
      end
    end

    it 'sells the whole position at market' do
      expect { described_class.new.run }.to output("Clear position SELL / 0.3\n").to_stdout
      expect(private_client).to have_received(:send_child_order)
        .with(product_code: 'FX_BTC_JPY', child_order_type: 'MARKET', side: 'SELL', size: 0.3)
    end

    it 'moves legacy completions out of subsequent scans and keeps blocking on an unverified stop' do
      directory = Bitflyer::Cli::StopSubmission.state_directory
      stop = Bitflyer::Cli::StopSubmission.new('key', { side: 'SELL', trigger_price: 995_000, size: 0.2 })
      records = Bitflyer::Cli::StopSubmissionRecord
      legacy_paths = [995_000, 994_000, 993_000].map do |price|
        parameters = [price, 0.2]
        digest = Digest::SHA256.hexdigest(parameters.map { |value| value.to_r.to_s }.to_json)
        "#{stop.path}.completed-#{digest}".tap { |path| records.write(path, 'completed:accepted', parameters) }
      end
      records.write(stop.path, 'unverified', [992_000, 0.2])
      parameters = [995_000, 0.2]
      expect(stop.reconcile(nil, nil)).to eq(['accepted', 'COMPLETED', legacy_paths.first, parameters])

      expect { described_class.new.run }.to raise_error(Thor::Error, /protective stop submission is unverified/)
      archive_directory = File.join(directory, 'completed')
      expect(Dir.children(directory)).to contain_exactly('completed', File.basename(stop.path))
      expect(Dir.children(archive_directory)).to match_array(legacy_paths.map { |path| File.basename(path) })
      archived_path = File.join(archive_directory, File.basename(legacy_paths.first))
      expect(stop.reconcile(nil, nil)).to eq(['accepted', 'COMPLETED', archived_path, parameters])

      allow(Dir).to receive(:children).and_call_original
      expect(Dir).to receive(:children).with(directory).once.and_call_original
      expect(Dir).not_to receive(:children).with(archive_directory)
      expect { described_class.new.run }.to raise_error(Thor::Error, /protective stop submission is unverified/)
      expect(private_client).not_to have_received(:send_child_order)
    end

    it 'does not submit an order if syncing the submission directory fails' do
      directory = Bitflyer::Cli::CounterTradeSubmission.state_directory
      directory_handle = instance_double(File)
      allow(File).to receive(:open).and_call_original
      allow(File).to receive(:open).with(directory, File::RDONLY).and_yield(directory_handle)
      allow(directory_handle).to receive(:fsync).and_raise(Errno::EIO)

      expect { described_class.new.run }.to raise_error(Errno::EIO)
      expect(private_client).not_to have_received(:send_child_order)
    end

    it 'syncs every new directory entry before sending the first order' do
      root = Bitflyer::Cli::CounterTradeSubmission.state_directory
      parent = File.join(root, 'bitflyer-cli')
      directory = File.join(parent, 'counter-trades')
      parent_handle = instance_double(File, fsync: 0)
      root_handle = instance_double(File, fsync: 0)
      allow(Bitflyer::Cli::CounterTradeSubmission).to receive(:state_directory).and_return(directory)
      allow(File).to receive(:open).and_call_original
      allow(File).to receive(:open).with(parent, File::RDONLY).and_yield(parent_handle)
      allow(File).to receive(:open).with(root, File::RDONLY).and_yield(root_handle)
      allow(private_client).to receive(:send_child_order) do
        expect(parent_handle).to have_received(:fsync).once
        expect(root_handle).to have_received(:fsync).once
        Bitflyer::Cli::PersistentHTTPClient::PostResponse.new(http_status, accepted)
      end

      expect { described_class.new.run }.to output("Clear position SELL / 0.3\n").to_stdout
    end
  end

  context 'when checking active OCO exits' do
    let(:position_side) { 'BUY' }
    let(:positions) { [position(side: position_side, price: 1_000_000, size: 0.2)] }
    let(:parent) { { 'id' => 1, 'parent_order_id' => 'JCO-oco', 'parent_order_type' => 'OCO' } }
    let(:detail) { { 'order_method' => 'OCO', 'parameters' => legs } }
    let(:legs) { [oco_leg('SELL'), oco_leg('SELL')] }

    before do
      stub_responses(private_client, parent_orders: [parent])
      allow(private_client).to receive(:parent_order).with(parent_order_id: 'JCO-oco').and_return(detail)
    end

    def oco_leg(side, product_code = 'FX_BTC_JPY')
      { 'product_code' => product_code, 'side' => side }
    end

    it 'blocks a market sell for a long position' do
      expect { run_command }.to raise_error(Thor::Error, /Active OCO exit.*JCO-oco/)
      expect(private_client).not_to have_received(:send_child_order)
    end

    context 'when the list omits the parent order type' do
      let(:parent) { { 'id' => 1, 'parent_order_id' => 'JCO-oco' } }

      it 'blocks the offset using the order method from the detail' do
        expect { run_command }.to raise_error(Thor::Error, /Active OCO exit.*JCO-oco/)
        expect(private_client).not_to have_received(:send_child_order)
      end
    end

    context 'with a short position and a conflicting second leg' do
      let(:position_side) { 'SELL' }
      let(:legs) { [oco_leg('BUY', 'BTC_JPY'), oco_leg('BUY')] }

      it 'blocks a market buy' do
        expect { run_command }.to raise_error(Thor::Error, /Active OCO exit.*JCO-oco/)
        expect(private_client).not_to have_received(:send_child_order)
      end
    end

    context 'with unverifiable details' do
      it 'blocks submission when the lookup times out' do
        allow(private_client).to receive(:parent_order).with(parent_order_id: 'JCO-oco').and_raise(Net::ReadTimeout)

        expect { run_command }.to raise_error(Thor::Error, /Could not verify active OCO exits.*JCO-oco/)
        expect(private_client).not_to have_received(:send_child_order)
      end

      context 'when the response omits a leg' do
        let(:legs) { [oco_leg('BUY')] }

        it 'blocks submission' do
          expect { run_command }.to raise_error(Thor::Error, /Could not verify active OCO exits.*JCO-oco/)
          expect(private_client).not_to have_received(:send_child_order)
        end
      end
    end

    context 'with verified nonconflicting legs' do
      let(:legs) { [oco_leg('BUY'), oco_leg('SELL', 'BTC_JPY')] }

      it 'allows the market sell' do
        expect { run_command }.to output("Clear position SELL / 0.2\n").to_stdout
        expect(private_client).to have_received(:send_child_order)
          .with(product_code: 'FX_BTC_JPY', child_order_type: 'MARKET', side: 'SELL', size: 0.2).once
      end
    end
  end

  context 'when checking for active protective stops' do
    let(:positions) { [position(side: 'BUY', price: 1_000_000, size: 0.2)] }
    let(:stop) do
      { 'id' => 1, 'parent_order_id' => 'JCO-stop', 'parent_order_type' => 'STOP', 'side' => 'SELL', 'size' => 0.2 }
    end

    it 'allows an offset when the active orders contain no protective stop for the position' do
      stub_responses(private_client, parent_orders: [stop.merge('side' => 'BUY'), { 'parent_order_type' => 'LIMIT' }])

      expect { run_command }.to output("Clear position SELL / 0.2\n").to_stdout
      expect(private_client).to have_received(:send_child_order)
        .with(product_code: 'FX_BTC_JPY', child_order_type: 'MARKET', side: 'SELL', size: 0.2).once
    end

    %w[STOP_LIMIT TRAIL].each do |type|
      context "with an active standalone #{type} order" do
        let(:entry) { stop.merge('parent_order_type' => type, 'parent_order_id' => 'JCO-conditional') }
        let(:parameter) { { 'product_code' => 'FX_BTC_JPY', 'condition_type' => type } }

        it 'blocks a same-side order identified by the list row' do
          stub_responses(private_client, parent_orders: [entry])
          expect(private_client).not_to receive(:parent_order)

          expect { run_command }.to raise_error(Thor::Error, /Active protective stop.*JCO-conditional/)
          expect(private_client).not_to have_received(:send_child_order)
        end

        it 'allows an opposite-side order identified by the list row' do
          stub_responses(private_client, parent_orders: [entry.merge('side' => 'BUY')])
          expect(private_client).not_to receive(:parent_order)

          expect { run_command }.to output("Clear position SELL / 0.2\n").to_stdout
          expect(private_client).to have_received(:send_child_order)
            .with(product_code: 'FX_BTC_JPY', child_order_type: 'MARKET', side: 'SELL', size: 0.2).once
        end

        it 'blocks a same-side order when the side must be resolved from the parent detail' do
          stub_responses(private_client, parent_orders: [entry.except('side')],
                                         parent_order: { 'order_method' => 'SIMPLE',
                                                         'parameters' => [parameter.merge('side' => 'SELL')] })

          expect { run_command }.to raise_error(Thor::Error, /Active protective stop.*JCO-conditional/)
          expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-conditional')
          expect(private_client).not_to have_received(:send_child_order)
        end

        it 'allows an order whose opposite side is verified in the parent detail' do
          stub_responses(private_client, parent_orders: [entry.except('side')],
                                         parent_order: { 'order_method' => 'SIMPLE',
                                                         'parameters' => [parameter.merge('side' => 'BUY')] })

          expect { run_command }.to output("Clear position SELL / 0.2\n").to_stdout
          expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-conditional')
          expect(private_client).to have_received(:send_child_order)
            .with(product_code: 'FX_BTC_JPY', child_order_type: 'MARKET', side: 'SELL', size: 0.2).once
        end

        it 'blocks when the parent detail does not establish the side' do
          stub_responses(private_client, parent_orders: [entry.except('side')],
                                         parent_order: { 'order_method' => 'SIMPLE', 'parameters' => [parameter] })

          expect { run_command }.to raise_error(Thor::Error, /Could not verify active protective stops.*JCO-conditional/)
          expect(private_client).not_to have_received(:send_child_order)
        end

        it 'reports the parent order ID and blocks when the detail omits the condition type' do
          stub_responses(private_client, parent_orders: [entry.except('side')],
                                         parent_order: { 'order_method' => 'SIMPLE', 'parameters' => [
                                           parameter.except('condition_type').merge('side' => 'BUY')
                                         ] })

          expect { run_command }.to raise_error(Thor::Error, /Could not verify active protective stops.*JCO-conditional/)
          expect(private_client).not_to have_received(:send_child_order)
        end

        it 'reports the parent order ID and blocks when the detail has no parameters' do
          stub_responses(private_client, parent_orders: [entry.except('side')],
                                         parent_order: { 'order_method' => 'SIMPLE', 'parameters' => [] })

          expect { run_command }.to raise_error(Thor::Error, /Could not verify active protective stops.*JCO-conditional/)
          expect(private_client).not_to have_received(:send_child_order)
        end
      end
    end

    it 'aborts without recording or submitting an offset when a stop flattens the position during lookup' do
      allow(private_client).to receive(:parent_orders) do
        allow(private_client).to receive(:positions).and_return([])
        []
      end

      expect { run_command }.to raise_error(Thor::Error, /Net exposure changed/)
      expect(private_client).not_to have_received(:send_child_order)
      path = File.join(Bitflyer::Cli::CounterTradeSubmission.state_directory, 'FX_BTC_JPY.json')
      expect(File).not_to exist(path)
    end

    it 'blocks even a smaller protective stop on a later page' do
      first_page = (2..101).map { |id| { 'id' => id, 'parent_order_type' => 'LIMIT' } }
      query = { product_code: 'FX_BTC_JPY', parent_order_state: 'ACTIVE', count: 100 }
      allow(private_client).to receive(:parent_orders).with(**query, before: nil).and_return(first_page)
      allow(private_client).to receive(:parent_orders).with(**query, before: 2).and_return([stop.merge('size' => 0.01)])

      expect { run_command }.to raise_error(Thor::Error, /Active protective stop.*JCO-stop/)
      expect(private_client).not_to have_received(:send_child_order)
    end

    it 'blocks when pagination cannot advance' do
      page = (1..100).map { |id| { 'id' => id, 'parent_order_type' => 'LIMIT' } }
      stub_responses(private_client, parent_orders: page)

      expect { run_command }.to raise_error(Thor::Error, /Could not paginate/)
      expect(private_client).not_to have_received(:send_child_order)
    end

    it 'blocks when a stop with an unresolved side cannot be verified from its detail' do
      stub_responses(private_client, parent_orders: [stop.merge('side' => nil)], parent_order: { 'status' => -200 })

      expect { run_command }.to raise_error(Thor::Error, /Could not verify active protective stops.*JCO-stop/)
      expect(private_client).not_to have_received(:send_child_order)
    end

    it 'escapes terminal controls in the ID for a malformed detail lookup failure' do
      id = "JCO\r\n\e[2J"
      stub_responses(private_client, parent_orders: [stop.merge('side' => nil, 'parent_order_id' => id)],
                                     parent_order: { 'status' => -200 })

      expect { run_command }
        .to raise_error(Thor::Error, /Could not verify active protective stops.*JCO\\r\\n\\e\[2J/)
      expect(private_client).not_to have_received(:send_child_order)
    end

    it 'blocks a same-side stop resolved from its detail when the list side is missing' do
      stub_responses(private_client, parent_orders: [stop.merge('side' => nil)],
                                     parent_order: { 'order_method' => 'SIMPLE', 'parameters' => [
                                       { 'product_code' => 'FX_BTC_JPY', 'condition_type' => 'STOP', 'side' => 'SELL' }
                                     ] })

      expect { run_command }.to raise_error(Thor::Error, /Active protective stop.*JCO-stop/)
      expect(private_client).not_to have_received(:send_child_order)
    end

    it 'proceeds past an opposite-side stop resolved from its detail when the list side is missing' do
      stub_responses(private_client, parent_orders: [stop.merge('side' => nil)],
                                     parent_order: { 'order_method' => 'SIMPLE', 'parameters' => [
                                       { 'product_code' => 'FX_BTC_JPY', 'condition_type' => 'STOP', 'side' => 'BUY' }
                                     ] })

      expect { run_command }.to output("Clear position SELL / 0.2\n").to_stdout
      expect(private_client).to have_received(:send_child_order).once
    end

    it 'blocks a same-side stop resolved from its detail when the active row is missing its type' do
      stub_responses(private_client, parent_orders: [stop.except('parent_order_type')],
                                     parent_order: { 'order_method' => 'SIMPLE', 'parameters' => [
                                       { 'product_code' => 'FX_BTC_JPY', 'condition_type' => 'STOP', 'side' => 'SELL' }
                                     ] })

      expect { run_command }.to raise_error(Thor::Error, /Active protective stop.*JCO-stop/)
      expect(private_client).not_to have_received(:send_child_order)
    end

    it 'blocks when an active row with a missing type cannot be verified from its detail' do
      stub_responses(private_client, parent_orders: [stop.except('parent_order_type')], parent_order: { 'status' => -200 })

      expect { run_command }.to raise_error(Thor::Error, /Could not verify active protective stops.*JCO-stop/)
      expect(private_client).not_to have_received(:send_child_order)
    end

    it 'blocks when the list request times out' do
      allow(private_client).to receive(:parent_orders).and_raise(Net::ReadTimeout)

      expect { run_command }.to raise_error(Thor::Error, /Could not verify active protective stops/)
      expect(private_client).not_to have_received(:send_child_order)
    end
  end

  context 'with a net short position' do
    let(:positions) do
      [position(side: 'SELL', price: '1e6', size: '0.6'), position(side: 'BUY', price: 1_100_000, size: 0.1)]
    end

    it 'buys the net position at market' do
      expect { described_class.new.run }.to output("Clear position BUY / 0.5\n").to_stdout
      expect(private_client).to have_received(:send_child_order)
        .with(product_code: 'FX_BTC_JPY', child_order_type: 'MARKET', side: 'BUY', size: 0.5)
    end
  end

  context 'when the order is rejected' do
    let(:positions) { [position(side: 'BUY', price: 1_000_000, size: 0.1)] }
    let(:accepted) { { 'status' => -205 } }

    it 'raises with the exchange rejection and allows another submission' do
      expect { described_class.new.run }.to raise_error(Bitflyer::Cli::OrderRejected, /Order rejected:.*-205/)
      expect { described_class.new.run }.to raise_error(Bitflyer::Cli::OrderRejected, /Order rejected:.*-205/)
      expect(private_client).to have_received(:send_child_order).twice
    end
  end

  context 'when an offset might have been accepted' do
    let(:positions) { [position(side: 'BUY', price: 1_000_000, size: 0.2)] }

    context 'when the acceptance ID is a non-breaking space' do
      let(:accepted) { { 'child_order_acceptance_id' => "\u00A0" } }

      it 'retains an unverified record and prevents resubmission' do
        expect { described_class.new.run }.to raise_error(Thor::Error, /verify counter trade acceptance/) do |error|
          expect(JSON.parse(File.read(error.message.split.last))).to include('acceptance_id' => nil)
        end
        expect { described_class.new.run }.to raise_error(Thor::Error, /acceptance is unverified/)
        expect(private_client).to have_received(:send_child_order).once
      end
    end

    it 'blocks reconciliation and resubmission with a stored non-breaking space acceptance ID' do
      submission = Bitflyer::Cli::CounterTradeSubmission.new('FX_BTC_JPY', ENV.fetch('BITFLYER_API_KEY', nil))
      submission.synchronize { submission.record(BigDecimal('0.2'), "\u00A0") }

      expect(private_client).not_to receive(:child_order_by_acceptance_id)
      expect { described_class.new.run }.to raise_error(Thor::Error, /acceptance is unverified/)
      expect(private_client).not_to have_received(:send_child_order)
      expect(submission.pending).to include('acceptance_id' => "\u00A0")
    end

    it 'retains an unverified record after a timeout' do
      allow(private_client).to receive(:send_child_order).and_raise(Net::ReadTimeout)

      expect { described_class.new.run }.to raise_error(Thor::Error, /communication error/)
      expect { described_class.new.run }.to raise_error(Thor::Error, /acceptance is unverified/)
      expect(private_client).to have_received(:send_child_order).once
    end

    context 'with a negative fractional exchange status' do
      let(:accepted) { { 'status' => -1.5 } }

      it 'retains the unverified record and suppresses resubmission' do
        expect { described_class.new.run }.to raise_error(Thor::Error, /HTTP 200/)
        expect { described_class.new.run }.to raise_error(Thor::Error, /acceptance is unverified/)
        expect(private_client).to have_received(:send_child_order).once
      end
    end

    context 'with a gateway error carrying an exchange error body' do
      let(:http_status) { 502 }
      let(:accepted) { { 'status' => -205 } }

      it 'requires reconciliation before retrying' do
        expect { described_class.new.run }.to raise_error(Thor::Error, /HTTP 502/)
        expect { described_class.new.run }.to raise_error(Thor::Error, /acceptance is unverified/)
        expect(private_client).to have_received(:send_child_order).once
      end
    end

    it 'blocks a second API key while the original order is pending' do
      expect { described_class.new.run }.to output(/Clear position/).to_stdout
      allow(ENV).to receive(:fetch).with('BITFLYER_API_KEY', nil).and_return('other-key')

      expect { described_class.new.run }.to raise_error(Thor::Error, /original API key/)
      expect(private_client).to have_received(:send_child_order).once
    end

    it 'requires manual reconciliation when the previous order is absent from the history lookup' do
      acceptance_id = accepted.fetch('child_order_acceptance_id')
      allow(private_client).to receive(:child_order_by_acceptance_id)
        .with(product_code: 'FX_BTC_JPY', child_order_acceptance_id: acceptance_id).and_return([])

      expect { described_class.new.run }.to output(/Clear position/).to_stdout

      message = /#{Regexp.escape(acceptance_id)}.*absent from the order history lookup/
      expect { described_class.new.run }.to raise_error(Thor::Error, message) do |error|
        expect(File).to exist(error.message.split.last)
      end
      expect(private_client).to have_received(:send_child_order).once

      expect { described_class.new.run }.to raise_error(Thor::Error, message)
      expect(private_client).to have_received(:send_child_order).once
    end

    context 'with a malicious acceptance ID' do
      let(:accepted) { { 'child_order_acceptance_id' => "JRF\r\n\e[2J" } }

      it 'escapes terminal controls in the acceptance ID when the previous order is absent from the history lookup' do
        acceptance_id = accepted.fetch('child_order_acceptance_id')
        allow(private_client).to receive(:child_order_by_acceptance_id)
          .with(product_code: 'FX_BTC_JPY', child_order_acceptance_id: acceptance_id).and_return([])

        expect { described_class.new.run }.to output(/Clear position/).to_stdout

        path = File.join(Bitflyer::Cli::CounterTradeSubmission.state_directory, 'FX_BTC_JPY.json')
        message = 'Previous counter trade (JRF\\r\\n\\e[2J) is absent from the order history lookup. bitFlyer ' \
                  'omits a canceled, expired, or rejected order from this endpoint when it never received a fill, ' \
                  "so automatic reconciliation cannot establish the outcome.\n" \
                  'Check the order and exposure in bitFlyer before retrying. If manual reconciliation is needed, ' \
                  "see the counter_trade instructions. Record: #{path}"
        expect { described_class.new.run }.to raise_error(Thor::Error, message)
        expect(private_client).to have_received(:send_child_order).once
      end

      it 'escapes terminal controls in the acceptance ID for an ambiguous reconciliation diagnostic' do
        acceptance_id = accepted.fetch('child_order_acceptance_id')
        order = accepted.merge('child_order_state' => 'COMPLETED', 'executed_size' => 0.2)
        allow(private_client).to receive(:child_order_by_acceptance_id)
          .with(product_code: 'FX_BTC_JPY', child_order_acceptance_id: acceptance_id).and_return([order, order])

        expect { described_class.new.run }.to output(/Clear position/).to_stdout

        path = File.join(Bitflyer::Cli::CounterTradeSubmission.state_directory, 'FX_BTC_JPY.json')
        message = "Previous counter trade (JRF\\r\\n\\e[2J) is awaiting reconciliation.\n" \
                  'Check the order and exposure in bitFlyer before retrying. If manual reconciliation is needed, ' \
                  "see the counter_trade instructions. Record: #{path}"
        expect { described_class.new.run }.to raise_error(Thor::Error, message)
        expect(private_client).to have_received(:send_child_order).once
      end
    end

    it 'keeps reconciling a completed offset after a failed position lookup' do
      acceptance_id = accepted.fetch('child_order_acceptance_id')
      completed = accepted.merge('child_order_state' => 'COMPLETED', 'executed_size' => 0.2)
      allow(private_client).to receive(:child_order_by_acceptance_id)
        .with(product_code: 'FX_BTC_JPY', child_order_acceptance_id: acceptance_id).and_return([completed])
      allow(private_client).to receive(:positions)
        .and_return(positions, positions, { 'status' => -200, 'error_message' => 'Positions unavailable' }, [])

      expect { described_class.new.run }.to output(/Clear position/).to_stdout
      expect { described_class.new.run }
        .to raise_error(Thor::Error, /Could not confirm exposure after the previous counter trade:.*Positions unavailable/)
      expect { described_class.new.run }.to output("You don't have any position now.\n").to_stdout

      expect(private_client).to have_received(:child_order_by_acceptance_id).twice
      expect(private_client).to have_received(:send_child_order).once
    end
  end

end

describe 'Concurrent counter trades' do
  let(:script) do
    <<~'RUBY'
      require 'bitflyer/cli/command/counter_trade_command'

      $stdout.sync = true
      client = Object.new
      def client.positions
        return [] if ENV.fetch('PHASE') == 'visible'

        [{ 'side' => 'BUY', 'price' => 1_000_000, 'size' => 0.2 }]
      end

      def client.parent_orders(**)
        []
      end

      def client.send_child_order(product_code:, child_order_type:, side:, size:)
        File.open(ENV.fetch('ORDER_LOG'), 'a') { |log| log.puts "#{side} #{size}" }
        if ENV.fetch('PHASE') == 'first'
          puts 'Submitted'
          $stdin.gets
        end
        Bitflyer::Cli::PersistentHTTPClient::PostResponse.new(200, { 'child_order_acceptance_id' => 'accepted' })
      end

      def client.child_order_by_acceptance_id(product_code:, child_order_acceptance_id:)
        return [] if ENV.fetch('PHASE') == 'pending'

        [{ 'child_order_acceptance_id' => child_order_acceptance_id,
           'child_order_state' => 'COMPLETED', 'executed_size' => 0.2 }]
      end

      def client.close
        puts 'Client closed'
      end

      Bitflyer::Cli::PersistentHTTPClient.define_singleton_method(:new) { |*, **| client }
      command = CounterTradeCommand.new
      if ENV.fetch('PHASE') == 'pending'
        lock = File.join(Bitflyer::Cli::CounterTradeSubmission.state_directory, 'FX_BTC_JPY.json.lock')
        File.open(lock, 'r+') do |file|
          abort 'First process did not hold the lock' if file.flock(File::LOCK_EX | File::LOCK_NB)
        end
      end
      puts 'Ready'
      begin
        command.run
      rescue Thor::Error => e
        abort e.message
      end
    RUBY
  end

  it 'suppresses a concurrent offset and reconciles only after the fill is reflected in exposure' do
    lib = File.expand_path('../../../../lib', __dir__)
    Dir.mktmpdir do |directory|
      log = File.join(directory, 'orders')
      env = { 'XDG_STATE_HOME' => File.realpath(directory), 'ORDER_LOG' => log,
              'BITFLYER_API_KEY' => 'key', 'BITFLYER_API_SECRET' => 'secret' }
      command = [RbConfig.ruby, '-I', lib, '-e', script]

      Timeout.timeout(15) do
        Open3.popen3(env.merge('PHASE' => 'first'), *command) do |input, output, errors, first|
          expect(output.gets).to eq("Ready\n")
          expect(output.gets).to eq("Submitted\n")
          Open3.popen3(env.merge('PHASE' => 'pending'), *command) do |_, second_out, second_err, second|
            expect(second_out.gets).to eq("Ready\n")
            input.puts 'Continue'
            expect(first.value).to be_success, errors.read
            expect(output.read).to eq("Clear position SELL / 0.2\nClient closed\n")
            expect(second.value.exitstatus).to eq(1)
            expect(second_out.read).to eq("Client closed\n")
            expect(second_err.read).to include('absent from the order history lookup')
          ensure
            input.close
          end
        end

        stdout, stderr, status = Open3.capture3(env.merge('PHASE' => 'stale'), *command)
        expect(status.exitstatus).to eq(1)
        expect(stdout).to eq("Ready\nClient closed\n")
        expect(stderr).to include('exposure is not confirmed')

        stdout, stderr, status = Open3.capture3(env.merge('PHASE' => 'visible'), *command)
        expect(status).to be_success, stderr
        expect(stdout).to eq("Ready\nYou don't have any position now.\nClient closed\n")
        expect(File.readlines(log)).to eq(["SELL 0.2\n"])
      end
    end
  end
end

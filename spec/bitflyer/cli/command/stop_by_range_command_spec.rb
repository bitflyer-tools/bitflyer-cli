require 'spec_helper'
require 'timeout'

describe StopByRangeCommand, :stop_state do
  subject(:run_command) { run }

  let!(:private_client) { stub_persistent_client }
  let(:response) { { 'parent_order_acceptance_id' => 'JRF20180101-000000-000001' } }

  before do
    stub_responses(private_client, positions: positions, parent_orders: [], send_parent_order: post_response)
  end

  include_examples 'rejects malformed position snapshots', :send_parent_order
  include_examples 'rejects unrepresentable order sizes', :send_parent_order

  def run(range = 5000)
    described_class.new.run(thor_options(range: range))
  end

  def post_response(status = 200, body = response)
    Bitflyer::Cli::PersistentHTTPClient::PostResponse.new(status, body)
  end

  def stop_order(side:, trigger_price:, size:)
    {
      order_method: 'SIMPLE',
      parameters: [{ product_code: 'FX_BTC_JPY', condition_type: 'STOP', side: side, trigger_price: trigger_price,
                     size: size }]
    }
  end

  context 'without any position' do
    let(:positions) { [] }

    it 'does not send an order' do
      expect { run }.to output("You don't have any position now.\n").to_stdout
      expect(private_client).not_to have_received(:send_parent_order)
    end
  end

  context 'when the position lookup is rejected' do
    let(:positions) { { 'status' => -200 } }

    it 'reports the API status without constructing a position or sending an order' do
      expect(Position).not_to receive(:new)
      expect { run }
        .to raise_error(HasHTTPClient::PositionLookupFailed, /Failed to look up positions:.*-200/)
      expect(private_client).not_to have_received(:send_parent_order)
    end
  end

  context 'when a communication error interrupts the position lookup' do
    let(:positions) { [] }

    it 'reports a clean error instead of crashing' do
      allow(private_client).to receive(:positions).and_raise(SocketError, 'getaddrinfo failed')
      expect(Position).not_to receive(:new)

      expect { run }
        .to raise_error(HasHTTPClient::PositionLookupFailed, /Failed to look up positions:.*getaddrinfo failed/)
      expect(private_client).not_to have_received(:send_parent_order)
    end
  end

  context 'with a long position' do
    let(:positions) { [position(side: 'BUY', price: 1_000_000, size: 0.2)] }

    include_examples 'rejects unsafe submission state', Bitflyer::Cli::StopSubmission, :send_parent_order do
      def run_submission_command
        run
      end
    end

    [0, -5000].each do |range|
      it "rejects a range of #{range} without sending an order" do
        expect { run(range) }.to raise_error(Thor::Error, 'Range must be positive')
        expect(private_client).not_to have_received(:send_parent_order)
      end
    end

    [999_999.5, 1_000_000, 1_200_000].each do |range|
      it "rejects a nonpositive sell stop trigger from a range of #{range}" do
        expect { run(range) }.to raise_error(Thor::Error, 'Stop trigger price must be positive and finite.')
        expect(private_client).not_to have_received(:parent_orders)
        expect(private_client).not_to have_received(:send_parent_order)
      end
    end

    it 'sets a sell stop below the average price' do
      expect { run }.to output("Set stop order SELL / 995000.0 / 0.2\n").to_stdout
      expect(private_client).to have_received(:send_parent_order)
        .with(stop_order(side: 'SELL', trigger_price: 995_000.0, size: 0.2)).once
    end

    it 'bounds lock files when matching active stops cover more ranges than there are lock slots' do
      submission = Bitflyer::Cli::StopSubmission
      allow(private_client).to receive(:parent_orders)
        .and_return([{ 'parent_order_type' => 'STOP', 'parent_order_id' => 'JCO-stop' }])

      (1..(submission::LOCK_COUNT * 2)).each do |range|
        order = stop_order(side: 'SELL', trigger_price: 1_000_000.0 - range, size: 0.2)
        detail = order.transform_keys(&:to_s)
        detail['parameters'] = order.fetch(:parameters).map { |parameter| parameter.transform_keys(&:to_s) }
        allow(private_client).to receive(:parent_order).and_return(detail)
        expect { run(range) }.to output(/Existing stop order.*JCO-stop/).to_stdout
      end

      entries = Dir.children(submission.state_directory)
      expect(entries.size).to be_between(1, submission::LOCK_COUNT)
      expect(entries).to all(end_with('.lock'))
      expect(private_client).not_to have_received(:send_parent_order)
    end

    it 'uses the original record and lock slot to block resubmission after reordering stop fields' do
      directory = Bitflyer::Cli::StopSubmission.state_directory
      key = Digest::SHA256.hexdigest(['key', 'FX_BTC_JPY', 'STOP', 'SELL'].to_json)
      record_path = File.join(directory, key)
      acceptance_id = response.fetch('parent_order_acceptance_id')
      FileUtils.mkdir_p(directory)
      File.write(record_path, JSON.generate(status: "completed:#{acceptance_id}", parameters: [995_000.0, 0.2]))

      command = described_class.new
      allow(command).to receive(:current_stop).and_wrap_original do |original, range|
        original.call(range).to_a.reverse.to_h
      end

      expect { command.run(thor_options(range: 5000)) }
        .to output(/Previous stop order.*#{acceptance_id}.*COMPLETED/).to_stdout
      expect(Dir.children(directory)).to contain_exactly(key, "slot-#{key.to_i(16) % 64}.lock")
      expect(private_client).not_to have_received(:send_parent_order)
    end

    it 'renames the unverified record and syncs the directory tree before the first POST' do
      root = File.realpath(@stop_state_directory)
      directory = File.join(root, 'bitflyer-cli', 'stops')
      store = Bitflyer::Cli::StopSubmission
      allow(store).to receive(:state_directory).and_return(directory)
      synced = []
      allow(File).to receive(:open).and_wrap_original do |open, path, *args, **kwargs, &block|
        next open.call(path, *args, **kwargs, &block) unless args == [File::RDONLY] && kwargs.empty?

        records = Dir.children(directory).reject { |name| name.end_with?('.lock') }
        expect(records).to contain_exactly(match(/\A[0-9a-f]{64}\z/))
        expect(JSON.parse(File.read(File.join(directory, records.first))).fetch('status')).to eq('unverified')
        open.call(path, *args) do |handle|
          allow(handle).to receive(:fsync).and_wrap_original do |fsync|
            fsync.call.tap { synced << path }
          end
          block.call(handle)
        end
      end
      allow(private_client).to receive(:send_parent_order) do
        expect(synced).to eq(Pathname.new(directory).ascend.map(&:to_s))
        post_response(503, {})
      end

      expect { run }.to raise_error(store::Unverified, /HTTP 503/)
    end

    it 'does not POST if syncing an ancestor of the submission directory fails' do
      root = File.realpath(@stop_state_directory)
      directory = File.join(root, 'bitflyer-cli', 'stops')
      directory_handle = instance_double(File)
      allow(Bitflyer::Cli::StopSubmission).to receive(:state_directory).and_return(directory)
      allow(File).to receive(:open).and_call_original
      allow(File).to receive(:open).with(root, File::RDONLY).and_yield(directory_handle)
      allow(directory_handle).to receive(:fsync).and_raise(Errno::EIO)

      expect { run }.to raise_error(Errno::EIO)
      expect(private_client).not_to have_received(:send_parent_order)
    end

    it 'does not submit when an external stop closes the position during active-order lookup' do
      allow(private_client).to receive(:parent_orders).with(hash_including(parent_order_state: 'ACTIVE')) do
        stub_responses(private_client, positions: [])
        []
      end

      expect { run }.to output("You don't have any position now.\n").to_stdout
      expect(private_client).not_to have_received(:send_parent_order)
    end

    it 'does not replace a canceled stop when the position changes during reconciliation' do
      expect { run }.to output(/Set stop order/).to_stdout
      reduced_positions = [position(side: 'BUY', price: 1_000_000, size: 0.1)]
      allow(private_client).to receive(:parent_orders).with(hash_including(parent_order_state: 'CANCELED')) do
        stub_responses(private_client, positions: reduced_positions)
        [response.merge('executed_size' => 0)]
      end

      expect { run }.to raise_error(StopByRangeCommand::LookupFailed, /Position changed/)
      expect(private_client).to have_received(:send_parent_order).once
    end

    it 'aborts when the refreshed position requires a different stop' do
      reduced_positions = [position(side: 'BUY', price: 1_000_000, size: 0.1)]
      allow(private_client).to receive(:positions).and_return(positions, reduced_positions)

      expect { run }.to raise_error(StopByRangeCommand::LookupFailed, /Position changed/)
      expect(private_client).not_to have_received(:send_parent_order)
    end

    it 'rejects a nonpositive trigger from the refreshed position' do
      refreshed_positions = [position(side: 'BUY', price: 5000, size: 0.2)]
      allow(private_client).to receive(:positions).and_return(positions, refreshed_positions)

      expect { run }.to raise_error(Thor::Error, 'Stop trigger price must be positive and finite.')
      expect(private_client).not_to have_received(:parent_orders)
      expect(private_client).not_to have_received(:send_parent_order)
    end

    it 'submits only once when another invocation starts before acceptance is visible' do
      first = second = nil
      posting = Queue.new
      continue_post = Queue.new
      second_position = Queue.new
      allow(private_client).to receive(:positions) do
        second_position << true if Thread.current[:second_stop_run]
        positions
      end
      allow(private_client).to receive(:send_parent_order) do
        if !Thread.current[:second_stop_run]
          posting << true
          continue_post.pop
        end
        post_response
      end

      expect do
        Timeout.timeout(5) do
          first = Thread.new { run }
          posting.pop
          second = Thread.new do
            Thread.current[:second_stop_run] = true
            run
          end
          second_position.pop
          continue_post << true
          [first, second].each(&:value)
        end
      end.to output(/Set stop order.*awaiting confirmation/m).to_stdout
      expect(private_client).to have_received(:send_parent_order).once
    ensure
      [first, second].compact.each { |thread| thread.kill.join }
    end

    it 'allows replacement after the accepted stop is canceled with zero fills' do
      expect { run }.to output(/Set stop order/).to_stdout
      allow(private_client).to receive(:parent_orders)
        .with(hash_including(parent_order_state: 'CANCELED')).and_return([response.merge('executed_size' => 0)])

      expect { run }.to output(/Set stop order/).to_stdout
      expect(private_client).to have_received(:send_parent_order).twice
    end

    [
      ['CANCELED', 0.05, /executed 0.05 BTC/],
      ['CANCELED', nil, /unconfirmed executed size/],
      ['EXPIRED', 0.05, /executed 0.05 BTC/],
      ['REJECTED', nil, /unconfirmed executed size/]
    ].each do |state, size, message|
      it "retains a #{state} stop with executed size #{size.inspect} while the position is unchanged" do
        expect { run }.to output(/Set stop order/).to_stdout
        directory = Bitflyer::Cli::StopSubmission.state_directory
        record = Dir.glob(File.join(directory, '*')).find { |path| !path.end_with?('.lock') }
        allow(private_client).to receive(:parent_orders)
          .with(hash_including(parent_order_state: state)).and_return([response.merge('executed_size' => size)])

        expect { run }.to raise_error(Thor::Error, message) do |error|
          expect(error.message).to include(state, record)
        end
        expect(JSON.parse(File.read(record)).fetch('status')).to eq(response.fetch('parent_order_acceptance_id'))
        expect(private_client).to have_received(:send_parent_order).once
      end
    end

    context 'with a malicious parent order acceptance ID' do
      let(:response) { { 'parent_order_acceptance_id' => "JRF\r\n\e[2J" } }

      it 'escapes terminal controls in the retained stop order ID while confirming zero fill' do
        expect { run }.to output(/Set stop order/).to_stdout
        directory = Bitflyer::Cli::StopSubmission.state_directory
        record = Dir.glob(File.join(directory, '*')).find { |path| !path.end_with?('.lock') }
        allow(private_client).to receive(:parent_orders)
          .with(hash_including(parent_order_state: 'CANCELED')).and_return([response.merge('executed_size' => 0.05)])

        message = 'Previous stop order (JRF\\r\\n\\e[2J, CANCELED) executed 0.05 BTC. ' \
                  'Wait for the position to reflect the fill before retrying. ' \
                  "Submission record: #{record}"
        expect { run }.to raise_error(Thor::Error, message)
        expect(JSON.parse(File.read(record)).fetch('status')).to eq(response.fetch('parent_order_acceptance_id'))
        expect(private_client).to have_received(:send_parent_order).once
      end
    end

    context 'when reconciling a stop against paginated history' do
      def stub_canceled_history(full_pages)
        allow(private_client).to receive(:parent_orders)
          .with(hash_including(parent_order_state: 'CANCELED')) do |query|
            last_id = (query[:before] || (full_pages * 100) + 1) - 1
            last_id.downto([last_id - 99, 1].max).map { |id| { 'id' => id } }
          end
      end

      before do
        expect { run }.to output(/Set stop order/).to_stdout
        allow(private_client).to receive(:parent_orders)
          .with(hash_including(parent_order_state: 'COMPLETED')).and_return([response])
      end

      [7, 11].each do |full_pages|
        it "retains the pending record when #{full_pages} full canceled pages consume the history budget" do
          stub_canceled_history(full_pages)
          directory = Bitflyer::Cli::StopSubmission.state_directory
          records = Dir.children(directory).reject { |name| name.end_with?('.lock') }
          expect(records.size).to eq(1)
          record_path = File.join(directory, records.first)
          acceptance_id = response.fetch('parent_order_acceptance_id')

          expect { run }.to raise_error(Thor::Error, /requires reconciliation after 10 history requests/) do |error|
            expect(error.message).to include(record_path)
          end
          expect(JSON.parse(File.read(record_path)).fetch('status')).to eq(acceptance_id)
          expect(private_client).to have_received(:parent_orders).exactly(12).times
          expect(private_client).not_to have_received(:parent_orders).with(hash_including(parent_order_state: 'COMPLETED'))
          expect(private_client).to have_received(:send_parent_order).once
        end
      end

      it 'reconciles completion on the last allowed history request' do
        stub_canceled_history(6)

        expect { run }.to output(/Previous stop order.*COMPLETED.*Completed submission record/m).to_stdout
        expect(private_client).to have_received(:parent_orders).exactly(12).times
        expect(private_client).to have_received(:send_parent_order).once
      end

      context 'with a malicious parent order acceptance ID' do
        let(:response) { { 'parent_order_acceptance_id' => "JRF\r\n\e[2J" } }

        it 'escapes terminal controls in the pending stop order ID after exhausting history requests' do
          stub_canceled_history(7)
          directory = Bitflyer::Cli::StopSubmission.state_directory
          records = Dir.children(directory).reject { |name| name.end_with?('.lock') }
          record_path = File.join(directory, records.first)
          acceptance_id = response.fetch('parent_order_acceptance_id')

          message = 'Stop order JRF\\r\\n\\e[2J still requires reconciliation after 10 history requests. ' \
                    "Submission record: #{record_path}"
          expect { run }.to raise_error(Thor::Error, message)
          expect(JSON.parse(File.read(record_path)).fetch('status')).to eq(acceptance_id)
          expect(private_client).to have_received(:parent_orders).exactly(12).times
          expect(private_client).to have_received(:send_parent_order).once
        end
      end
    end

    it 'does not replace a completed stop across two runs with the same stale position' do
      expect { run }.to output(/Set stop order/).to_stdout
      allow(private_client).to receive(:parent_orders)
        .with(hash_including(parent_order_state: 'COMPLETED')).and_return([response], [])

      2.times do
        expect { run }.to output(/Previous stop order.*#{response.values.first}.*COMPLETED/).to_stdout
      end
      expect(private_client).to have_received(:send_parent_order).once
    end

    it 'places a stop with a different trigger after reconciling the original as completed' do
      expect { run }.to output(/Set stop order/).to_stdout
      allow(private_client).to receive(:parent_orders)
        .with(hash_including(parent_order_state: 'COMPLETED')).and_return([response])

      expect { run(6000) }.to output("Set stop order SELL / 994000.0 / 0.2\n").to_stdout
      expect(private_client).to have_received(:send_parent_order)
        .with(stop_order(side: 'SELL', trigger_price: 994_000.0, size: 0.2)).once
    end

    it 'places a stop for a new position after recording the original completion' do
      expect { run }.to output(/Set stop order/).to_stdout
      allow(private_client).to receive(:parent_orders)
        .with(hash_including(parent_order_state: 'COMPLETED')).and_return([response], [])
      expect { run }.to output(/Previous stop order.*COMPLETED/).to_stdout

      allow(private_client).to receive(:positions).and_return([position(side: 'BUY', price: 1_100_000, size: 0.1)])
      expect { run }.to output("Set stop order SELL / 1095000.0 / 0.1\n").to_stdout
      expect(private_client).to have_received(:send_parent_order)
        .with(stop_order(side: 'SELL', trigger_price: 1_095_000.0, size: 0.1)).once
    end

    it 'blocks retrying the original completed stop after a different stop is rejected' do
      expect { run }.to output(/Set stop order/).to_stdout
      allow(private_client).to receive(:parent_orders)
        .with(hash_including(parent_order_state: 'COMPLETED')).and_return([response], [])
      rejection = Bitflyer::Cli::PersistentHTTPClient::PostResponse.new(
        400, 'status' => -200, 'error_message' => 'Order rejected'
      )
      allow(private_client).to receive(:send_parent_order)
        .with(stop_order(side: 'SELL', trigger_price: 994_000.0, size: 0.2)).and_return(rejection)

      expect { run(6000) }.to raise_error(Bitflyer::Cli::OrderRejected, 'Order rejected')
      directory = Bitflyer::Cli::StopSubmission.state_directory
      expect(Dir.children(directory)).to contain_exactly('completed', /\Aslot-\d+\.lock\z/)
      expect { run }.to output(%r{Previous stop order.*#{response.values.first}.*COMPLETED.*#{directory}/completed/}m).to_stdout
      expect(private_client).to have_received(:send_parent_order).exactly(2).times
    end

    it 'keeps a completed stop after a different accepted stop is canceled without fills' do
      original_id = response.fetch('parent_order_acceptance_id')
      replacement = response.merge('parent_order_acceptance_id' => 'JRF-replacement')
      allow(private_client).to receive(:send_parent_order)
        .with(stop_order(side: 'SELL', trigger_price: 994_000.0, size: 0.2))
        .and_return(Bitflyer::Cli::PersistentHTTPClient::PostResponse.new(200, replacement))

      expect { run }.to output(/Set stop order/).to_stdout
      allow(private_client).to receive(:parent_orders)
        .with(hash_including(parent_order_state: 'COMPLETED')).and_return([response], [])
      expect { run(6000) }.to output(/Set stop order/).to_stdout
      allow(private_client).to receive(:parent_orders)
        .with(hash_including(parent_order_state: 'CANCELED')).and_return([replacement.merge('executed_size' => 0)])

      2.times do
        expect { run }.to output(/Previous stop order.*#{original_id}.*COMPLETED/).to_stdout
      end
      expect(private_client).to have_received(:send_parent_order).exactly(2).times
    end

    ['', 'completed:'].each do |prefix|
      it "requires reconciliation for a legacy #{prefix.empty? ? 'acceptance ID' : 'completion marker'}" do
        stop = stop_order(side: 'SELL', trigger_price: 995_000.0, size: 0.2).fetch(:parameters).first
        submission = Bitflyer::Cli::StopSubmission.new('key', stop)
        FileUtils.mkdir_p(File.dirname(submission.path))
        File.write(submission.path, "#{prefix}#{response.fetch('parent_order_acceptance_id')}")
        allow(private_client).to receive(:parent_orders)
          .with(hash_including(parent_order_state: 'COMPLETED')).and_return([response])

        expect { run(6000) }.to raise_error(Bitflyer::Cli::StopSubmission::Unverified,
                                           /unknown parameters.*requires reconciliation.*#{Regexp.escape(submission.path)}/m)
        expect(private_client).not_to have_received(:send_parent_order)
      end
    end

    context 'with a malicious parent order acceptance ID reconciled as completed' do
      let(:response) { { 'parent_order_acceptance_id' => "JRF\r\n\e[2J" } }

      it 'escapes terminal controls in the previous stop order ID when reconciliation completes' do
        expect { run }.to output(/Set stop order/).to_stdout
        allow(private_client).to receive(:parent_orders)
          .with(hash_including(parent_order_state: 'COMPLETED')).and_return([response])
        acceptance_id = response.fetch('parent_order_acceptance_id')
        escaped_id = Regexp.escape(Bitflyer::Cli::TerminalText.escape(acceptance_id))

        expect { run }.to output(/Previous stop order.*\(#{escaped_id}\): COMPLETED/).to_stdout
        expect(private_client).to have_received(:send_parent_order).once
      end
    end

    it 'does not resubmit when the position disappears while another invocation checks completion' do
      first = second = nil
      checking_completion = Queue.new
      second_snapshot = Queue.new
      expect { run }.to output(/Set stop order/).to_stdout
      stale_positions = positions
      allow(private_client).to receive(:positions) do
        next stale_positions unless Thread.current[:second_stop_run]
        next [] if Thread.current[:read_stop_position]

        Thread.current[:read_stop_position] = true
        second_snapshot << true
        stale_positions
      end
      allow(private_client).to receive(:parent_orders).with(hash_including(parent_order_state: 'COMPLETED')) do
        checking_completion << true
        second_snapshot.pop
        [response]
      end

      expect do
        Timeout.timeout(5) do
          first = Thread.new { run }
          checking_completion.pop
          second = Thread.new do
            Thread.current[:second_stop_run] = true
            run
          end
          [first, second].each(&:value)
        end
      end.to output(/Previous stop order.*COMPLETED.*You don't have any position now\./m).to_stdout
      expect(private_client).to have_received(:send_parent_order).once
    ensure
      [first, second].compact.each { |thread| thread.kill.join }
    end

    it 'reports the recorded stop when a retry changes the range and position size' do
      expect { run }.to output(/Set stop order/).to_stdout
      stub_responses(private_client, positions: [position(side: 'BUY', price: 1_000_000, size: 0.3)])

      id = response.fetch('parent_order_acceptance_id')
      expect { run(6000) }.to output("Previous stop order SELL / 995000.0 / 0.2 (#{id}): awaiting confirmation\n")
        .to_stdout
      expect(private_client).to have_received(:send_parent_order).once
    end

    it 'reports an unresolved legacy acceptance ID with unavailable parameters' do
      stop = stop_order(side: 'SELL', trigger_price: 995_000.0, size: 0.2).fetch(:parameters).first
      submission = Bitflyer::Cli::StopSubmission.new('key', stop)
      id = response.fetch('parent_order_acceptance_id')
      FileUtils.mkdir_p(File.dirname(submission.path))
      File.write(submission.path, id)

      expect { run(6000) }.to output("Previous stop order (#{id}): awaiting confirmation (parameters unavailable)\n")
        .to_stdout
      expect(private_client).not_to have_received(:send_parent_order)
    end

    it 'submits once and reports the pending submission across ranges when both runs overlap' do
      first = second = nil
      posting = Queue.new
      continue_post = Queue.new

      allow(private_client).to receive(:send_parent_order) do
        posting << true
        continue_post.pop
        post_response
      end

      expect do
        Timeout.timeout(5) do
          first = Thread.new { run(5000) }
          posting.pop
          second = Thread.new { run(6000) }
          continue_post << true
          [first, second].each(&:value)
        end
      end.to output(/Set stop order.*Previous stop order.*awaiting confirmation/m).to_stdout
      expect(private_client).to have_received(:send_parent_order).once
    ensure
      [first, second].compact.each { |thread| thread.kill.join }
    end

    it 'keeps an unverified stop record when the acceptance ID is a non-breaking space' do
      stub_responses(private_client, send_parent_order: post_response(200, { 'parent_order_acceptance_id' => "\u00A0" }))

      expect { run }.to raise_error(Bitflyer::Cli::StopSubmission::Unverified, /verify stop order acceptance/) do |error|
        expect(JSON.parse(File.read(error.message.split.last)).fetch('status')).to eq('unverified')
      end
      expect { run }.to raise_error(Bitflyer::Cli::StopSubmission::Unverified, /unverified.*awaiting confirmation/)
      expect(private_client).to have_received(:send_parent_order).once
    end

    it 'keeps the stop pending after a transport failure' do
      allow(private_client).to receive(:send_parent_order).and_raise(Timeout::Error)
      expect { run }.to raise_error(Bitflyer::Cli::StopSubmission::Unverified, /communication error/)

      expect { run(6000) }.to raise_error(Bitflyer::Cli::StopSubmission::Unverified,
                                         %r{Stop order SELL / 995000\.0 / 0\.2 is unverified and awaiting confirmation})
      expect(private_client).to have_received(:send_parent_order).once
    end

    context 'with active parent orders' do
      let(:parent) { { 'id' => 1, 'parent_order_id' => 'JCO-stop', 'parent_order_type' => 'STOP' } }
      let(:parameters) do
        {
          'product_code' => 'FX_BTC_JPY', 'condition_type' => 'STOP', 'side' => 'SELL',
          'trigger_price' => 995_000, 'size' => 0.2, 'price' => 0, 'offset' => 0
        }
      end

      def stub_parent_detail(method: 'SIMPLE', parameters: [self.parameters])
        stub_responses(private_client, parent_order: { 'order_method' => method, 'parameters' => parameters })
      end

      it 'fetches only the matching stop detail after 20 opposite-side stops' do
        opposite_stops = (2..21).map do |id|
          parent.merge('id' => id, 'parent_order_id' => "JCO-buy-#{id}", 'side' => 'BUY')
        end
        stub_responses(private_client, parent_orders: opposite_stops + [parent.merge('side' => 'SELL')])
        stub_parent_detail(parameters: [parameters.merge('side' => 'BUY')])
        allow(private_client).to receive(:parent_order).with(parent_order_id: 'JCO-stop')
          .and_return('order_method' => 'SIMPLE', 'parameters' => [parameters])

        expect { run }.to output(/Existing stop order.*JCO-stop/).to_stdout
        expect(private_client).to have_received(:parent_order).once
        expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-stop')
        expect(private_client).not_to have_received(:send_parent_order)
      end

      [{}, { 'side' => 'UNKNOWN' }].each do |metadata|
        it "verifies stop details when the list side is #{metadata.fetch('side', 'missing')}" do
          stub_responses(private_client, parent_orders: [parent.merge(metadata)])
          stub_parent_detail

          expect { run }.to output(/Existing stop order.*JCO-stop/).to_stdout
          expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-stop').once
          expect(private_client).not_to have_received(:send_parent_order)
        end
      end

      it 'submits a stop when detail confirms a different-size stop is on the opposite side' do
        stub_responses(private_client, parent_orders: [parent.merge('parent_order_id' => 'JCO-buy', 'size' => 0.1)])
        stub_parent_detail(parameters: [parameters.merge('side' => 'BUY', 'size' => 0.1)])

        expect { run }.to output(/Set stop order/).to_stdout
        expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-buy').once
        expect(private_client).to have_received(:send_parent_order).once
      end

      it 'blocks submission when detail confirms a different-size stop is on the same side' do
        stub_responses(private_client, parent_orders: [parent.merge('size' => 0.1)])
        stub_parent_detail(parameters: [parameters.merge('size' => 0.1)])

        expect { run }.to raise_error(Thor::Error, 'Conflicting active stop orders: JCO-stop')
        expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-stop').once
        expect(private_client).not_to have_received(:send_parent_order)
      end

      [nil, 'UNKNOWN'].each do |type|
        it "verifies stop details when the active row's type is #{type || 'missing'}" do
          order = type ? parent.merge('parent_order_type' => type) : parent.except('parent_order_type')
          stub_responses(private_client, parent_orders: [order])
          stub_parent_detail

          expect { run }.to output(/Existing stop order.*JCO-stop/).to_stdout
          expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-stop').once
          expect(private_client).not_to have_received(:send_parent_order)
        end
      end

      it 'reports a conflict for a same-side stop resolved from detail when the active row is missing its type' do
        stub_responses(private_client, parent_orders: [parent.except('parent_order_type')])
        stub_parent_detail(parameters: [parameters.merge('trigger_price' => 990_000)])

        expect { run }.to raise_error(Thor::Error, 'Conflicting active stop orders: JCO-stop')
        expect(private_client).not_to have_received(:send_parent_order)
      end

      it 'aborts without submitting when an active row with a missing type cannot be resolved' do
        stub_responses(private_client, parent_orders: [parent.except('parent_order_type')],
                                       parent_order: { 'status' => -200 })

        expect { run }.to raise_error(StopByRangeCommand::LookupFailed, /JCO-stop/)
        expect(private_client).not_to have_received(:send_parent_order)
      end

      it 'escapes terminal controls in a malformed parent order detail lookup failure' do
        id = "JCO\r\n\e[2J"
        order = parent.except('parent_order_type').merge('parent_order_id' => id)
        stub_responses(private_client, parent_orders: [order], parent_order: { 'status' => -200 })
        escaped_id = Regexp.escape(Bitflyer::Cli::TerminalText.escape(id))

        expect { run }
          .to raise_error(StopByRangeCommand::LookupFailed, /Failed to look up parent order #{escaped_id}/)
        expect(private_client).not_to have_received(:send_parent_order)
      end

      it 'fetches only the matching stop detail after 20 same-side stops with a different size' do
        other_stops = (2..21).map do |id|
          parent.merge('id' => id, 'parent_order_id' => "JCO-other-#{id}", 'side' => 'SELL', 'size' => 0.02)
        end
        matching_stop = parent.merge('side' => 'SELL', 'size' => 0.01)
        stub_responses(private_client, positions: positions.map { |position| position.merge('size' => 0.01) },
                                       parent_orders: other_stops + [matching_stop])
        stub_parent_detail(parameters: [parameters.merge('size' => 0.02)])
        allow(private_client).to receive(:parent_order).with(parent_order_id: 'JCO-stop')
          .and_return('order_method' => 'SIMPLE', 'parameters' => [parameters.merge('size' => 0.01)])

        expect { run }.to output(/Existing stop order.*JCO-stop/).to_stdout
        expect(private_client).to have_received(:parent_order).once
        expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-stop')
        expect(private_client).not_to have_received(:send_parent_order)
      end

      it 'reports conflicts for same-side stops with a different size without fetching their detail' do
        other_stops = (2..21).map do |id|
          parent.merge('id' => id, 'parent_order_id' => "JCO-other-#{id}", 'side' => 'SELL', 'size' => 0.02)
        end
        stub_responses(private_client, parent_orders: other_stops, parent_order: {})
        ids = other_stops.map { |order| order.fetch('parent_order_id') }

        expect { run }.to raise_error(Thor::Error, "Conflicting active stop orders: #{ids.join(', ')}")
        expect(private_client).not_to have_received(:parent_order)
        expect(private_client).not_to have_received(:send_parent_order)
      end

      [{}, { 'size' => '0.02 BTC' }, { 'size' => 0 }, { 'size' => -0.02 }, { 'size' => '1e999' }].each do |metadata|
        it "verifies stop details when the list size is #{metadata.fetch('size', 'missing')}" do
          stub_responses(private_client, parent_orders: [parent.merge(metadata)])
          stub_parent_detail

          expect { run }.to output(/Existing stop order.*JCO-stop/).to_stdout
          expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-stop').once
          expect(private_client).not_to have_received(:send_parent_order)
        end
      end

      it 'submits once and reports the existing stop on the next invocation' do
        expect { run }.to output(/Set stop order/).to_stdout
        stub_responses(private_client, parent_orders: [parent.merge(response)])
        stub_parent_detail

        expect { run }.to output("Existing stop order SELL / 995000.0 / 0.2 (JCO-stop)\n").to_stdout
        expect(private_client).to have_received(:parent_orders)
          .with(product_code: 'FX_BTC_JPY', parent_order_state: 'ACTIVE', count: 100, before: nil).twice
        expect(private_client).to have_received(:parent_order).with(parent_order_id: 'JCO-stop')
        expect(private_client).to have_received(:send_parent_order).once

        stub_responses(private_client, parent_orders: [])
        allow(private_client).to receive(:parent_orders)
          .with(hash_including(parent_order_state: 'CANCELED')).and_return([response.merge('executed_size' => 0)])
        expect { run }.to output(/Set stop order/).to_stdout
        expect(private_client).to have_received(:send_parent_order).twice
      end

      it 'remembers the acceptance ID after the stop becomes active and then completes' do
        expect { run }.to output(/Set stop order/).to_stdout
        allow(private_client).to receive(:parent_orders)
          .with(hash_including(parent_order_state: 'ACTIVE')).and_return([parent.merge(response)], [])
        stub_parent_detail

        expect { run }.to output(/Existing stop order/).to_stdout
        allow(private_client).to receive(:parent_orders)
          .with(hash_including(parent_order_state: 'COMPLETED')).and_return([response])
        expect { run }.to output(/Previous stop order.*COMPLETED/).to_stdout
        expect(private_client).to have_received(:send_parent_order).once
      end

      it 'checks subsequent pages for a matching stop' do
        first_page = (2..101).map { |id| { 'id' => id, 'parent_order_type' => 'OCO' } }
        allow(private_client).to receive(:parent_orders).with(hash_including(before: nil)).and_return(first_page)
        allow(private_client).to receive(:parent_orders).with(hash_including(before: 2)).and_return([parent])
        stub_parent_detail

        expect { run }.to output(/Existing stop order.*JCO-stop/).to_stdout
        expect(private_client).not_to have_received(:send_parent_order)
      end

      it 'reports a full-size stop at a different trigger without submitting another stop' do
        stub_responses(private_client, parent_orders: [parent])
        stub_parent_detail

        expect { run(10_000) }.to raise_error(Thor::Error, 'Conflicting active stop orders: JCO-stop')
        expect(private_client).not_to have_received(:send_parent_order)
      end

      it 'reports conflicts on every page, including stops covering only part of the position' do
        first_page = (3..101).map { |id| { 'id' => id, 'parent_order_type' => 'OCO' } }
        first_page << parent.merge('id' => 2, 'parent_order_id' => 'JCO-partial', 'side' => 'SELL', 'size' => 0.1)
        allow(private_client).to receive(:parent_orders).with(hash_including(before: nil)).and_return(first_page)
        allow(private_client).to receive(:parent_orders).with(hash_including(before: 2)).and_return([parent])
        stub_parent_detail(parameters: [parameters.merge('size' => 0.1)])

        expect { run }.to raise_error(Thor::Error, 'Conflicting active stop orders: JCO-partial, JCO-stop')
        expect(private_client).not_to have_received(:send_parent_order)
      end

      it 'prefers an exact match after encountering a conflict' do
        conflict = parent.merge('id' => 2, 'parent_order_id' => 'JCO-conflict')
        stub_responses(private_client, parent_orders: [conflict, parent])
        stub_parent_detail
        allow(private_client).to receive(:parent_order).with(parent_order_id: 'JCO-conflict')
          .and_return('order_method' => 'SIMPLE', 'parameters' => [parameters.merge('trigger_price' => 994_000)])

        expect { run }.to output("Existing stop order SELL / 995000.0 / 0.2 (JCO-stop)\n").to_stdout
        expect(private_client).not_to have_received(:send_parent_order)
      end

      {
        'product_code' => 'BTC_JPY', 'condition_type' => 'STOP_LIMIT', 'side' => 'BUY'
      }.each do |key, value|
        it "submits a stop when the active order has a different #{key}" do
          stub_responses(private_client, parent_orders: [parent.merge('size' => parameters.fetch('size'))])
          stub_parent_detail(parameters: [parameters.merge(key => value)])

          expect { run }.to output(/Set stop order/).to_stdout
          expect(private_client).to have_received(:send_parent_order).once
        end
      end

      it 'submits a stop when the matching leg belongs to a linked strategy' do
        stub_responses(private_client, parent_orders: [parent.merge('parent_order_type' => 'OCO')])

        expect { run }.to output(/Set stop order/).to_stdout
        expect(private_client).to have_received(:send_parent_order).once
      end

      it 'aborts without submitting when the active order list is unavailable' do
        stub_responses(private_client, parent_orders: { 'status' => -200 })

        expect { run }.to raise_error(StopByRangeCommand::LookupFailed, /active parent orders/)
        expect(private_client).not_to have_received(:send_parent_order)
      end

      it 'aborts without submitting when the stop details are unavailable' do
        stub_responses(private_client, parent_orders: [parent], parent_order: { 'status' => -200 })

        expect { run }.to raise_error(StopByRangeCommand::LookupFailed, /JCO-stop/)
        expect(private_client).not_to have_received(:send_parent_order)
      end
    end

    context 'when the exchange status is a negative fraction' do
      let(:response) { { 'status' => -1.5 } }

      it 'retains the unverified record and suppresses resubmission' do
        expect { run }.to raise_error(Bitflyer::Cli::StopSubmission::Unverified, /HTTP 200/)
        expect { run }.to raise_error(Bitflyer::Cli::StopSubmission::Unverified, /unverified.*awaiting confirmation/)
        expect(private_client).to have_received(:send_parent_order).once
      end
    end

    context 'when the stop order is rejected' do
      before do
        stub_responses(private_client, send_parent_order: post_response(400, {
                         'status' => -200, 'error_message' => 'Order rejected'
                       }))
      end

      it 'raises with the exchange rejection' do
        expect { run }.to raise_error(Bitflyer::Cli::OrderRejected, 'Order rejected')
        stub_responses(private_client, send_parent_order: post_response)
        expect { run }.to output(/Set stop order/).to_stdout
      end
    end
  end

  context 'with a short position' do
    let(:positions) { [position(side: 'SELL', price: '1e6', size: '0.2')] }

    it 'sets a buy stop above the average price' do
      expect { run }.to output("Set stop order BUY / 1005000.0 / 0.2\n").to_stdout
      expect(private_client).to have_received(:send_parent_order)
        .with(stop_order(side: 'BUY', trigger_price: 1_005_000.0, size: 0.2))
    end

    it 'rejects an infinite buy stop trigger' do
      expect { run(Float::INFINITY) }.to raise_error(Thor::Error, 'Stop trigger price must be positive and finite.')
      expect(private_client).not_to have_received(:parent_orders)
      expect(private_client).not_to have_received(:send_parent_order)
    end
  end

  context 'with a fractional short break-even price' do
    let(:positions) do
      [position(side: 'SELL', price: 10_000, size: 0.01), position(side: 'SELL', price: 10_001, size: 0.03)]
    end
    let(:buy_stop) { stop_order(side: 'BUY', trigger_price: 10_002, size: 0.04) }

    it 'adds the range to 10,000.75 yen before rounding the buy trigger up' do
      expect { run(0.5) }.to output(/Set stop order BUY/).to_stdout
      expect(private_client).to have_received(:send_parent_order).with(buy_stop)
    end

    it 'recognizes an active stop at the final trigger price' do
      parent = { 'id' => 1, 'parent_order_id' => 'JCO-stop', 'parent_order_type' => 'STOP' }
      parameters = buy_stop.fetch(:parameters).map { |parameter| parameter.transform_keys(&:to_s) }
      stub_responses(private_client, parent_orders: [parent],
                                     parent_order: { 'order_method' => 'SIMPLE', 'parameters' => parameters })

      expect { run(0.5) }.to output(/Existing stop order BUY.*JCO-stop/).to_stdout
      expect(private_client).not_to have_received(:send_parent_order)
    end
  end

  context 'with a net long position' do
    let(:positions) do
      [position(side: 'BUY', price: 1_000_000, size: 0.3), position(side: 'SELL', price: 1_100_000, size: 0.1)]
    end

    it 'sets a sell stop below the net entry price' do
      expect { run }.to output("Set stop order SELL / 945000.0 / 0.2\n").to_stdout
      expect(private_client).to have_received(:send_parent_order)
        .with(stop_order(side: 'SELL', trigger_price: 945_000.0, size: 0.2))
    end
  end

  context 'with offsetting positions' do
    let(:positions) do
      [position(side: 'BUY', price: 1_000_000, size: 0.1), position(side: 'SELL', price: 1_100_000, size: 0.1)]
    end

    it 'does not send an order' do
      expect { run }.to output("You don't have any position now.\n").to_stdout
      expect(private_client).not_to have_received(:send_parent_order)
    end
  end
end

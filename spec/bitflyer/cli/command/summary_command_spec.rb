require 'spec_helper'
require 'tempfile'
require 'timeout'
require 'tmpdir'

describe SummaryCommand do
  let!(:private_client) { stub_persistent_client }
  let!(:realtime_client) { stub_realtime_client }
  let(:positions) { [position(side: 'BUY', price: 1_000_000, size: 0.1)] }
  let(:executions_callback) { [] }
  let(:disconnect_callback) { [] }
  let(:opening_executions) { [] }

  before do
    stub_responses(private_client, positions: positions, collateral: { 'collateral' => 50_000 })
    allow(realtime_client).to receive(:executions_fx_btc_jpy=) do |callback|
      executions_callback << callback
      opening_executions.shift(opening_executions.size).each { |batch| callback.call(batch) }
    end
    allow(realtime_client).to receive(:disconnected=) { |callback| disconnect_callback << callback }
  end

  def run_once(command)
    run_iterations(command)
  end

  it 'creates, subscribes, and shuts down a separate execution feed for each run' do
    second_client = instance_double(Bitflyer::Cli::RealtimeClient)
    command = described_class.new

    [realtime_client, second_client].each do |client|
      expect(Bitflyer::Cli::RealtimeClient).to receive(:new).ordered.and_return(client)
      expect(client).to receive(:disconnected=).with(an_instance_of(Proc)).ordered
      expect(client).to receive(:executions_fx_btc_jpy=).with(an_instance_of(Proc)).ordered
      expect(client).to receive(:shutdown).ordered
    end

    capture_stdout { 2.times { run_once(command) } }
  end

  context 'when the initial position lookup is rejected' do
    let(:positions) { { 'status' => -200, 'error_message' => 'Invalid API key' } }

    it 'reports the API error and skips account rendering' do
      expect(Position).not_to receive(:new)
      expect(Thread).not_to receive(:new)
      expect(Bitflyer::Cli::RealtimeClient).not_to receive(:new)
      expect { described_class.new.run }
        .to raise_error(HasHTTPClient::PositionLookupFailed, /Failed to look up positions:.*-200.*Invalid API key/)
      expect(private_client).not_to have_received(:collateral)
      expect(private_client).to have_received(:close).once
    end
  end

  context 'when a communication error interrupts the initial collateral lookup' do
    {
      'a socket error' => [SocketError, 'getaddrinfo failed'],
      'a timeout' => [Timeout::Error, 'execution expired'],
      'an HTTP 5xx response' => [Net::HTTPBadResponse, 'HTTP request failed (status 500)']
    }.each do |description, (error_class, message)|
      context "with #{description}" do
        it 'reports a clean startup error instead of crashing' do
          allow(private_client).to receive(:collateral).and_raise(error_class, message)
          expect(Thread).not_to receive(:new)
          expect(Bitflyer::Cli::RealtimeClient).not_to receive(:new)

          expect { described_class.new.run }
            .to raise_error(HasHTTPClient::AccountLookupFailed, /Failed to look up account:.*#{Regexp.escape(message)}/)
          expect(private_client).to have_received(:close).once
        end
      end
    end
  end

  context 'without any position' do
    let(:positions) { [] }

    it 'renders the empty position' do
      output = capture_stdout { run_once(described_class.new) }

      expect(output).to include('Position: 0 * 0.0')
    end
  end

  context 'with an invalid collateral response' do
    {
      'a rejected response' => [{ 'status' => -1, 'error_message' => 'Collateral unavailable' }, /-1.*Collateral unavailable/],
      'a rejected response with collateral' => [{ 'status' => -1, 'collateral' => 60_000 }, /-1/],
      'a missing value' => [{}, /\{\}/],
      'a null value' => [{ 'collateral' => nil }, /nil/]
    }.each do |description, (response, details)|
      context "with #{description}" do
        let(:error) { /Failed to look up collateral:.*#{details}/ }

        it 'reports the startup failure and skips the feed and balance rendering' do
          stub_responses(private_client, collateral: response)
          expect(Thread).not_to receive(:new)
          expect(Bitflyer::Cli::RealtimeClient).not_to receive(:new)

          expect { described_class.new.run }.to raise_error(HasHTTPClient::AccountLookupFailed, error)
          expect(private_client).to have_received(:close).once
        end

        it 'reports the refresh failure and marks both previous account figures as stale' do
          command = described_class.new
          opening_executions << [{ 'price' => 2_000_000 }]
          stub_responses(
            private_client,
            positions: [position(side: 'BUY', price: 2_000_000, size: 0.2)],
            collateral: response
          )

          expect { command.send(:update_balance) }.to output(error).to_stderr
          output = capture_stdout { run_once(command) }
          expect(output).to include('Position: 1,000,000 * 0.1', 'Balance:  150,000', '[stale]')
        end
      end
    end
  end

  it 'renders a balance of zero when the collateral lookup succeeds with zero' do
    stub_responses(private_client, collateral: { 'collateral' => 0 })
    command = described_class.new
    opening_executions << [{ 'price' => 1_000_000 }]

    expect(capture_stdout { run_once(command) }).to match(/Balance:  0 +\(/)
  end

  it 'reports a rejected refresh and shows saved account data as stale until a successful refresh' do
    command = described_class.new
    stub_responses(private_client, positions: { 'status' => -200 })
    allow(Thread).to receive(:new).and_yield
    expect(command).to receive(:sleep).with(5).ordered
    expect(command).to receive(:sleep).with(5).ordered.and_raise(Interrupt)
    expect { capture_stdout { command.run } }.to output(/Failed to look up positions:.*-200/).to_stderr
    expect(private_client).to have_received(:collateral).once
    opening_executions << [{ 'price' => 1_000_000 }]
    refresh = -> { refresh_account(command, price: 1_000_000, size: 0.2, collateral: 60_000) }
    stale, recovered = capture_stdout { run_iterations(command, refresh) }.split("\e[4F\e[0J").drop(1)

    expect(stale).to include('Current:  1,000,000', 'Position: 1,000,000 * 0.1', 'Balance:  50,000', '[stale]')
    expect(recovered).to include('Position: 1,000,000 * 0.2', 'Balance:  60,000')
    expect(recovered).not_to include('[stale]')
  end

  it 'keeps polling and marks the snapshot stale after a malformed HTTP header response' do
    command = described_class.new
    allow(Thread).to receive(:new).and_yield
    allow(private_client).to receive(:positions).and_raise(Net::HTTPHeaderSyntaxError, 'malformed header')
    expect(command).to receive(:sleep).with(5).ordered
    expect(command).to receive(:sleep).with(5).ordered.and_raise(Interrupt)

    capture_stdout { command.run }

    opening_executions << [{ 'price' => 1_000_000 }]
    refresh = -> { refresh_account(command, price: 1_000_000, size: 0.2, collateral: 60_000) }
    stale, recovered = capture_stdout { run_iterations(command, refresh) }.split("\e[4F\e[0J").drop(1)

    expect(stale).to include('Current:  1,000,000', 'Position: 1,000,000 * 0.1', 'Balance:  50,000', '[stale]')
    expect(recovered).to include('Position: 1,000,000 * 0.2', 'Balance:  60,000')
    expect(recovered).not_to include('[stale]')
  end

  it 'loads the account once at startup and waits five seconds between refreshes' do
    expect(private_client).to receive(:positions).ordered
    expect(private_client).to receive(:collateral).ordered
    command = described_class.new

    allow(Thread).to receive(:new).and_yield
    expect(command).to receive(:sleep).with(5).ordered
    expect(private_client).to receive(:positions).ordered
    expect(private_client).to receive(:collateral).ordered
    expect(command).to receive(:sleep).with(5).ordered.and_raise(Interrupt)

    capture_stdout { command.run }
  end

  it 'prints the current price, spread and balance with profit' do
    command = described_class.new
    opening_executions << [{ 'price' => 1_005_000 }, { 'price' => 1_010_000 }]

    output = capture_stdout { run_once(command) }

    expect(output).to include('Current:  1,010,000', 'Position: 1,000,000 * 0.1', 'Balance:  51,000')
    expect(output).to include("Spread:   +\e[0;32;49m10,000\e[0m", "(+\e[0;32;49m1,000\e[0m)")
  end

  it 'renders a negative spread and loss in red' do
    command = described_class.new
    opening_executions << [{ 'price' => 990_000 }]

    output = capture_stdout { run_once(command) }

    expect(output).to include("Spread:   \e[0;31;49m-10,000\e[0m")
    expect(output).to include("Balance:  #{'49,000'.ljust(15)} (\e[0;31;49m-1,000\e[0m)")
  end

  it 'keeps the last complete account data until a scheduled refresh succeeds' do
    command = described_class.new
    execution = [{ 'price' => 1_000_000 }]
    opening_executions << execution
    new_positions = [position(side: 'BUY', price: 1_100_000, size: 0.2)]
    expect(private_client).to receive(:positions).ordered.and_return(new_positions)
    expect(private_client).to receive(:collateral).ordered.and_raise(IOError)
    expect(private_client).to receive(:positions).ordered.and_return(new_positions)
    expect(private_client).to receive(:collateral).ordered.and_return('collateral' => 60_000)

    poller = nil
    allow(command).to receive(:start_feed).and_wrap_original { |start| start.call.tap(&:join) }
    allow(Thread).to receive(:new) do |&poll|
      poller = Fiber.new(&poll)
      poller.resume
      instance_double(Thread, kill: nil, join: nil)
    end
    allow(command).to receive(:sleep).with(5) { Fiber.yield }
    expect(command).to receive(:sleep).with(0.1).exactly(5).times.and_invoke(
      ->(_) { poller.resume },
      ->(_) { disconnect_callback.last.call(nil) },
      ->(_) { poller.resume },
      ->(_) { executions_callback.last.call(execution) },
      ->(_) { raise Interrupt }
    )

    initial, stale, disconnected, refreshed, recovered = capture_stdout { command.run }.split("\e[4F\e[0J").drop(1)
    expect(initial).to include('Position: 1,000,000 * 0.1', 'Balance:  50,000')
    expect(initial).not_to include('[stale]')
    expect(stale).to include('Position: 1,000,000 * 0.1', 'Balance:  50,000', '[stale]')
    expect(disconnected).to include('Current:  Stale', 'Balance:  N/A (N/A) [stale]')
    expect(refreshed).to include('Position: 1,100,000 * 0.2', 'Balance:  N/A (N/A)')
    expect(refreshed).not_to include('[stale]')
    expect(recovered).to include('Position: 1,100,000 * 0.2', 'Balance:  40,000')
    expect(recovered).not_to include('[stale]')
  end

  it 'shows the previous account snapshot until collateral arrives' do
    command = described_class.new
    opening_executions << [{ 'price' => 2_000_000 }]
    collateral_started = Queue.new
    release_collateral = Queue.new
    allow(private_client).to receive(:positions).and_return([position(side: 'BUY', price: 2_000_000, size: 0.2)])
    allow(private_client).to receive(:collateral) do
      collateral_started << true
      release_collateral.pop
      { 'collateral' => 60_000 }
    end

    refresh = Thread.new { command.send(:update_balance) }
    Timeout.timeout(5) { collateral_started.pop }
    output = capture_stdout { run_once(command) }
    expect(output).to include('Position: 1,000,000 * 0.1', 'Balance:  150,000')

    opening_executions << [{ 'price' => 2_000_000 }]
    release_collateral << true
    Timeout.timeout(5) { refresh.value }
    output = capture_stdout { run_once(command) }
    expect(output).to include('Position: 2,000,000 * 0.2', 'Balance:  60,000')
  ensure
    refresh&.kill
    refresh&.join
  end

  it 'keeps the previous account snapshot when fetching collateral fails' do
    command = described_class.new
    opening_executions << [{ 'price' => 2_000_000 }]
    allow(private_client).to receive(:positions).and_return([position(side: 'BUY', price: 2_000_000, size: 0.2)])
    allow(private_client).to receive(:collateral).and_raise(IOError, 'Collateral request failed')

    expect { command.send(:update_balance) }.to raise_error(IOError, 'Collateral request failed')
    output = capture_stdout { run_once(command) }
    expect(output).to include('Position: 1,000,000 * 0.1', 'Balance:  150,000')
  end

  it 'uses the same price for the entire frame when an execution arrives during rendering' do
    account_position = Position.new(positions)
    allow(Position).to receive(:new).with(positions).and_return(account_position)
    command = described_class.new
    opening_executions << [{ 'price' => 1_010_000 }]
    allow(account_position).to receive(:profit).and_wrap_original do |original, price|
      executions_callback.last.call([{ 'price' => 1_020_000 }])
      original.call(price)
    end

    output = capture_stdout { run_once(command) }

    expect(output).to include('Current:  1,010,000')
    expect(output).to match(/Spread:   \+.*10,000/).and match(/Balance:  51,000 +\(\+.*1,000/)
  end

  it 'shows no profit before any execution arrives' do
    output = capture_stdout { run_once(described_class.new) }

    expect(output).to include('Current:  Stale', 'Spread:   N/A', 'Balance:  N/A (N/A)')
  end

  {
    'missing' => {},
    'empty' => { 'price' => '' },
    'nonnumeric' => { 'price' => 'invalid' },
    'partially numeric' => { 'price' => '1010000invalid' },
    'zero' => { 'price' => 0 },
    'negative' => { 'price' => -1 },
    'NaN' => { 'price' => Float::NAN },
    'infinite' => { 'price' => Float::INFINITY },
    'overflowing' => { 'price' => '1e999' }
  }.each do |description, invalid_execution|
    it "ignores a #{description} execution price without renewing the last valid price" do
      command = described_class.new
      allow(command).to receive(:monotonic_time).and_return(100)
      opening_executions << [invalid_execution]
      changes = [
        -> { executions_callback.last.call([{ 'price' => 1_010_000 }]) },
        lambda {
          allow(command).to receive(:monotonic_time).and_return(129)
          executions_callback.last.call([invalid_execution])
        },
        -> { allow(command).to receive(:monotonic_time).and_return(130) },
        -> { executions_callback.last.call([invalid_execution]) },
        -> { executions_callback.last.call([{ 'price' => '1020000' }]) }
      ]

      frames = capture_stdout { run_iterations(command, *changes) }.split("\e[4F\e[0J").drop(1)
      expect(frames.size).to eq(4)
      stale, marked, expired, renewed = frames
      expect(stale).to include('Current:  Stale', 'Spread:   N/A', 'Balance:  N/A (N/A)')
      expect(marked).to include('Current:  1,010,000', 'Balance:  51,000')
      expect(expired).to eq(stale)
      expect(renewed).to include('Current:  1,020,000', 'Balance:  52,000')
    end
  end

  shared_examples 'an invalidated execution price' do
    it 'withholds market-derived values after an account refresh until a new execution arrives' do
      command = described_class.new
      allow(command).to receive(:monotonic_time).and_return(100)
      opening_executions << [{ 'price' => 1_010_000 }]
      frames = capture_stdout do
        run_iterations(
          command,
          -> { invalidate_price.call(command) },
          lambda {
            refresh_account(command, price: 1_010_000, size: 0.2, collateral: 60_000)
            executions_callback.last.call([])
          },
          -> { executions_callback.last.call([{ 'price' => 1_020_000 }]) }
        )
      end.split("\e[4F\e[0J").drop(1)
      expect(frames.first).to include('Balance:  51,000')
      expect(frames[-2]).to include(
        'Current:  Stale', 'Position: 1,010,000 * 0.2', 'Spread:   N/A', 'Balance:  N/A (N/A)'
      )
      expect(frames.last).to include('Current:  1,020,000', 'Balance:  62,000')
      expect(frames.last).to match(/Spread:   \+.*10,000/).and match(/\(\+.*2,000.*\)/)
    end
  end

  context 'when the WebSocket disconnects' do
    let(:invalidate_price) { ->(_command) { disconnect_callback.last.call(nil) } }

    it_behaves_like 'an invalidated execution price'
  end

  context 'when the execution feed stalls silently' do
    let(:invalidate_price) do
      lambda do |command|
        allow(command).to receive(:monotonic_time).and_return(129.9)
        allow(command).to receive(:monotonic_time).and_return(130)
      end
    end

    it_behaves_like 'an invalidated execution price'
  end

  it 'builds one frame while the account and fresh price stay the same' do
    command = described_class.new
    allow(command).to receive(:monotonic_time).and_return(100)
    execution = [{ 'price' => 1_010_000 }]
    opening_executions << execution
    repeat_price = lambda do
      allow(command).to receive(:monotonic_time).and_return(129)
      executions_callback.last.call(execution)
    end
    expect(command).to receive(:frame).once.and_call_original

    output = capture_stdout { run_iterations(command, -> {}, repeat_price, -> {}) }

    expect(output.scan("\e[4F\e[0J").size).to eq(1)
  end

  it 'draws once when different prices produce the same visible values' do
    command = described_class.new
    opening_executions << [{ 'price' => 1_010_000 }]
    expect(command).to receive(:frame).twice.and_call_original

    output = capture_stdout do
      run_iterations(command, -> {}, -> { executions_callback.last.call([{ 'price' => 1_010_000.5 }]) }, -> {})
    end

    expect(output.scan("\e[4F\e[0J").size).to eq(1)
    expect(output).to include('Current:  1,010,000')
  end

  it 'redraws on the next iteration after a price, position, spread or balance change' do
    command = described_class.new
    changes = [
      -> { executions_callback.last.call([{ 'price' => 1_010_000 }]) },
      -> { refresh_account(command, price: 1_000_000, size: 0.2, collateral: 50_000) },
      -> { refresh_account(command, price: 1_005_000, size: 0.2, collateral: 50_000) },
      -> { refresh_account(command, price: 1_005_000, size: 0.2, collateral: 60_000) }
    ]

    output = capture_stdout { run_iterations(command, *changes) }
    frames = output.split("\e[4F\e[0J").drop(1)

    expect(frames.size).to eq(5)
    expect(frames[0]).to include('Current:  Stale', 'Balance:  N/A (N/A)')
    expect(frames[1]).to include('Current:  1,010,000')
    expect(frames[2]).to include('Position: 1,000,000 * 0.2')
    expect(frames[3]).to match(/Spread:   \+.*5,000/)
    expect(frames[4]).to include('Balance:  61,000')
  end

  it 'redraws when the price expires and when the same price becomes fresh again' do
    command = described_class.new
    allow(command).to receive(:monotonic_time).and_return(100)
    execution = [{ 'price' => 1_010_000 }]
    opening_executions << execution
    expire_price = -> { allow(command).to receive(:monotonic_time).and_return(130) }
    renew_price = -> { executions_callback.last.call(execution) }
    expect(command).to receive(:frame).exactly(3).times.and_call_original

    output = capture_stdout { run_iterations(command, expire_price, -> {}, renew_price) }
    frames = output.split("\e[4F\e[0J").drop(1)

    expect(frames.size).to eq(3)
    expect(frames[0]).to include('Current:  1,010,000', 'Balance:  51,000')
    expect(frames[1]).to include('Current:  Stale', 'Spread:   N/A', 'Balance:  N/A (N/A)')
    expect(frames[2]).to include('Current:  1,010,000', 'Balance:  51,000')
  end

  it 'renders new prices without rereading position rows' do
    command = described_class.new
    expect(positions).not_to receive(:each)
    expect(positions).not_to receive(:inject)
    expect(positions.first).not_to receive(:[])

    opening_executions << [{ 'price' => 1_010_000 }]
    first_frame = capture_stdout { run_once(command) }
    opening_executions << [{ 'price' => 1_020_000 }]
    second_frame = capture_stdout { run_once(command) }

    expect(first_frame).to include('Position: 1,000,000 * 0.1', 'Balance:  51,000')
    expect(second_frame).to include('Position: 1,000,000 * 0.1', 'Balance:  52,000')
  end

  it 'stops the poller and restores stdout on each interrupted run' do
    command = described_class.new
    started = Queue.new
    workers = []

    allow(command).to receive(:sleep).with(5) do
      started << Thread.current
      Thread.stop
    end
    allow(command).to receive(:sleep).with(0.1) do
      workers << Timeout.timeout(5) { started.pop }
      expect(workers.select(&:alive?)).to eq([workers.last])
      expect($stdout.sync).to be(true)
      raise Interrupt
    end

    [false, true].each do |original_sync|
      output = capture_stdout do
        $stdout.sync = original_sync
        command.run

        expect(workers.last).not_to be_alive
        expect($stdout.sync).to eq(original_sync)
      end
      expect(output).to start_with("\e[?25l").and end_with("\e[?25h")
    end
    expect(workers.uniq.size).to eq(2)
  ensure
    workers&.each { |worker| worker.kill.join }
  end

  context 'with a fractional short break-even price' do
    let(:positions) do
      [position(side: 'SELL', price: 10_000, size: 0.01), position(side: 'SELL', price: 10_001, size: 0.03)]
    end

    it 'displays the position price in whole yen' do
      output = capture_stdout { run_once(described_class.new) }

      expect(output).to include("Position: 10,000 * -0.04\n")
    end
  end

  context 'with offsetting positions' do
    let(:positions) do
      [position(side: 'BUY', price: 1_000_000, size: 0.1), position(side: 'SELL', price: 1_100_000, size: 0.1)]
    end

    it 'shows zero net size and spread while retaining the profit' do
      command = described_class.new
      opening_executions << [{ 'price' => 1_010_000 }]

      output = capture_stdout { run_once(command) }

      expect(output).to include('Position: 0 * 0.0', "Spread:   +\e[0;32;49m0\e[0m", 'Balance:  60,000')
    end
  end

  context 'with a zero signed average and a nonzero net size' do
    let(:positions) do
      [position(side: 'BUY', price: 1_000_000, size: 0.2), position(side: 'SELL', price: 2_000_000, size: 0.1)]
    end

    it 'shows the spread from the signed average' do
      command = described_class.new
      opening_executions << [{ 'price' => 1_010_000 }]

      output = capture_stdout { run_once(command) }

      expect(output).to include('Position: 0 * 0.1')
      expect(output).to match(/Spread:   \+.*1,010,000/)
    end
  end

  context 'with alert options configured' do
    let(:notifier) { instance_double(Bitflyer::Cli::AlertNotifier, check_price: nil, check_balance: nil) }

    it 'builds an AlertNotifier from the webhook and threshold options' do
      expect(Bitflyer::Cli::AlertNotifier).to receive(:new)
        .with(webhook_url: 'https://example.com/hook', alert_price: 1_000_000, alert_balance: 40_000)
        .and_return(notifier)

      described_class.new(notify_webhook: 'https://example.com/hook', alert_price: 1_000_000, alert_balance: 40_000)
    end

    {
      'an API rejection' => -> { { 'status' => -1 } },
      'a communication error' => -> { raise IOError, 'Collateral request failed' }
    }.each do |description, failed_collateral|
      it "pauses and resumes balance alerts after #{description}" do
        expect(Bitflyer::Cli::AlertNotifier).to receive(:new).and_return(notifier)
        command = described_class.new(notify_webhook: 'https://example.com/hook')
        allow(private_client).to receive(:collateral).and_invoke(
          failed_collateral, -> { { 'collateral' => 48_000 } }
        )
        allow(command).to receive(:warn)
        opening_executions << [{ 'price' => 1_000_000 }]
        fail_refresh = lambda do
          executions_callback.last.call([{ 'price' => 900_000 }])
          command.send(:refresh_balance)
        end

        expect(notifier).to receive(:check_balance).with(50_000).ordered
        expect(notifier).to receive(:check_balance).with(nil).ordered
        expect(notifier).to receive(:check_balance).with(38_000).ordered

        capture_stdout { run_iterations(command, fail_refresh, -> { command.send(:refresh_balance) }) }
      end
    end
  end

  it 'alerts when the displayed balance drops below the threshold before the first account refresh' do
    command = described_class.new(notify_webhook: 'https://example.com/hook', alert_balance: 50_000)
    opening_executions << [{ 'price' => 1_000_000 }]
    allow(command).to receive(:enqueue_alert)
    move_price = ->(price) { executions_callback.last.call([{ 'price' => price }]) }

    output = capture_stdout do
      run_iterations(command, -> { move_price.call(999_995) }, -> { move_price.call(999_985) }, -> {})
    end

    expect(private_client).to have_received(:collateral).once
    _, fractional_loss, whole_loss = output.split("\e[4F\e[0J").drop(1)
    expect(fractional_loss).to include('Balance:  50,000')
    expect(whole_loss).to include('Balance:  49,999')
    expect(command).to have_received(:enqueue_alert).with('Balance alert: 49999 dropped below 50000').once
    expect(command).to have_received(:enqueue_alert).once
  end

  it 'delivers both price crossings from a batch before the next account refresh' do
    options = { webhook_url: 'https://example.com/hook', alert_price: 1_010_000 }
    notifier = Bitflyer::Cli::AlertNotifier.new(**options)
    allow(Bitflyer::Cli::AlertNotifier).to receive(:new).and_return(notifier)
    command = described_class.new(notify_webhook: options[:webhook_url], alert_price: options[:alert_price])
    opening_executions << [
      { 'price' => 1_000_000 }, { 'price' => 1_020_000 }, { 'price' => 'invalid' }, { 'price' => 1_005_000 }
    ]
    notifications = Queue.new
    allow(notifier).to receive(:deliver) { |message| notifications << message }
    allow(command).to receive(:render) do
      Timeout.timeout(5) do
        expect(notifications.pop).to eq('Price alert: 1020000.0 crossed 1010000')
        expect(notifications.pop).to eq('Price alert: 1005000.0 crossed 1010000')
      end
      raise Interrupt
    end

    capture_stdout { command.run }

    expect(private_client).to have_received(:collateral).once
  end

  it 'delivers to the webhook URL from a file after an HTTPS proxy rejects the first alert' do
    command = Tempfile.create('webhook') do |file|
      file.write(" https://example.com/hook/secret\r\n")
      file.flush
      described_class.new(notify_webhook_file: file.path, alert_price: 1_010_000)
    end
    allow(command).to receive(:start_feed).and_wrap_original { |start| start.call.tap(&:join) }
    opening_executions << [{ 'price' => 1_000_000 }, { 'price' => 1_020_000 }, { 'price' => 1_005_000 }]

    proxy_response = Net::HTTPProxyAuthenticationRequired.new('1.1', '407', 'Proxy Authentication Required')
    requests = Queue.new
    http = instance_double(Net::HTTP)
    allow(http).to receive(:request) do |request|
      requests << [request.path, JSON.parse(request.body).fetch('text')]
      instance_double(Net::HTTPOK, code: '200')
    end
    allow(Net::HTTP).to receive(:start).with('example.com', 443, use_ssl: true).and_invoke(
      ->(*) { proxy_response.value }, ->(*, &send_request) { send_request.call(http) }
    )
    allow(command).to receive(:render) do
      expect(Timeout.timeout(5) { requests.pop }).to eq(['/hook/secret', 'Price alert: 1005000.0 crossed 1010000'])
      raise Interrupt
    end

    expect { capture_stdout { command.run } }
      .to output("Failed to send alert webhook: Net::HTTPClientException\n").to_stderr
  end

  it 'keeps processing prices and rendering during queue overflow with a full stderr pipe' do
    options = { webhook_url: 'https://example.com/hook', alert_price: 1_000_000, alert_balance: 50_000 }
    notifier = Bitflyer::Cli::AlertNotifier.new(**options)
    allow(Bitflyer::Cli::AlertNotifier).to receive(:new).and_return(notifier)
    command = described_class.new(notify_webhook: options[:webhook_url])
    opening_executions << [{ 'price' => 990_000 }, { 'price' => 1_000_000 }]
    allow(command).to receive(:start_feed).and_wrap_original { |start| start.call.tap(&:join) }
    allow(command).to receive(:sleep).with(5) { Thread.stop }

    delivery_started = Queue.new
    release_delivery = Queue.new
    allow(notifier).to receive(:deliver) do
      delivery_started << true
      release_delivery.pop
    end

    with_full_stderr do |stderr_reader|
      expect(command).to receive(:sleep).with(0.1).twice.and_invoke(
        lambda do |_|
          delivery_started.pop
          batch = Array.new(SummaryCommand::ALERT_QUEUE_CAPACITY + 1) do |index|
            { 'price' => index.even? ? 990_000 : 1_000_000 }
          end
          feed_reader = Thread.start { executions_callback.last.call(batch) }
          begin
            feed_reader.value
          ensure
            feed_reader.kill.join
          end
        end,
        lambda do |_|
          release_delivery << true
          expect(stderr_reader.gets).to end_with("Dropped 2 alert webhook notification(s): delivery queue is full\n")
          raise Interrupt
        end
      )

      output = capture_stdout { Timeout.timeout(5) { command.run } }
      expect(output).to include('Current:  1,000,000', 'Current:  990,000', 'Balance:  49,000')
    end
  end

  it 'refreshes the balance during a blocked webhook request and delivers the next alert after invalid gzip' do
    command = described_class.new(
      notify_webhook: 'https://example.com/hook', alert_price: 1_010_000, alert_balance: 45_000
    )
    opening_executions << [{ 'price' => 1_000_000 }]
    allow(command).to receive(:start_feed).and_wrap_original { |start| start.call.tap(&:join) }
    allow(private_client).to receive(:collateral).and_return(
      { 'collateral' => 50_000 }, { 'collateral' => 40_000 }
    )

    poll_waiting = Queue.new
    poll_tick = Queue.new
    allow(command).to receive(:sleep).with(5) do
      poll_waiting << true
      poll_tick.pop
    end

    requests = Queue.new
    release_response = Queue.new
    http = instance_double(Net::HTTP)
    response = instance_double(Net::HTTPOK, code: '200')
    allow(Net::HTTP).to receive(:start).with('example.com', 443, use_ssl: true).and_yield(http)
    allow(http).to receive(:request) do |request|
      message = JSON.parse(request.body).fetch('text')
      requests << [message, Thread.current]
      if message.start_with?('Price alert:')
        release_response.pop
        raise Zlib::DataError
      end

      response
    end

    delivery_worker = nil
    allow(command).to receive(:render) do
      Timeout.timeout(5) do
        poll_waiting.pop
        command.send(:redraw, nil, nil)
        poll_tick << true
        poll_waiting.pop
        executions_callback.last.call([{ 'price' => 1_010_000 }])
        price_alert, delivery_worker = requests.pop
        expect(price_alert).to start_with('Price alert:')

        poll_tick << true
        poll_waiting.pop
        expect(requests).to be_empty
        command.send(:redraw, nil, nil)

        release_response << true
        balance_alert, worker = requests.pop
        expect(balance_alert).to start_with('Balance alert:')
        expect(worker).to eq(delivery_worker)
      end
      raise Interrupt
    end

    expect do
      expect(capture_stdout { command.run }).to include('Balance:  41,000')
    end.to output("Failed to send alert webhook: Zlib::DataError\n").to_stderr
    expect(delivery_worker).not_to be_alive
  end

  context 'without any alert options' do
    it 'does not build an alert notifier or evaluate alerts' do
      expect(Bitflyer::Cli::AlertNotifier).not_to receive(:new)

      capture_stdout { run_once(described_class.new) }
    end
  end

  context 'with an alert threshold but no webhook' do
    it 'rejects --alert-price without --notify-webhook before any lookup' do
      expect(private_client).not_to receive(:positions)

      expect { described_class.new(alert_price: 1_000_000) }
        .to raise_error(Thor::Error, 'Alert thresholds require --notify-webhook-file or --notify-webhook')
    end

    it 'rejects --alert-balance without --notify-webhook before any lookup' do
      expect(private_client).not_to receive(:positions)

      expect { described_class.new(alert_balance: 40_000) }
        .to raise_error(Thor::Error, 'Alert thresholds require --notify-webhook-file or --notify-webhook')
    end
  end

  context 'with a webhook file option' do
    it 'rejects a missing file before any lookup' do
      expect(private_client).not_to receive(:positions)
      Dir.mktmpdir do |directory|
        expect { described_class.new(notify_webhook_file: File.join(directory, 'missing')) }
          .to raise_error(Thor::Error, 'Could not read the file specified by --notify-webhook-file')
      end
    end

    %w[http ftp].each do |scheme|
      it "rejects #{scheme} URLs without exposing file contents" do
        expect(private_client).not_to receive(:positions)
        Tempfile.create('webhook') do |file|
          file.write("#{scheme}://example.com/hook/secret\n")
          file.flush
          expect { described_class.new(notify_webhook_file: file.path) }
            .to raise_error(Thor::Error, '--notify-webhook-file must contain a valid HTTPS URL')
        end
      end
    end

    it 'rejects supplying both webhook options before any lookup' do
      expect(private_client).not_to receive(:positions)

      expect { described_class.new(notify_webhook_file: 'webhook', notify_webhook: 'https://example.com/hook') }
        .to raise_error(Thor::Error, 'Use only one of --notify-webhook-file and --notify-webhook')
    end
  end

  ['', '/hook', 'https:///hook', 'http://example.com/hook', 'ftp://example.com/hook', 'https://exa mple.com/hook',
   'https://example.com:65536/hook'].each do |url|
    it "rejects the invalid webhook URL #{url.inspect} before any lookup" do
      expect(private_client).not_to receive(:positions)

      expect { described_class.new(notify_webhook: url) }
        .to raise_error(Thor::Error, '--notify-webhook must be a valid HTTPS URL')
    end
  end

  def run_iterations(command, *changes)
    allow(command).to receive(:start_feed).and_wrap_original { |start| start.call.tap(&:join) }
    allow(Thread).to receive(:new)
    allow(command).to receive(:sleep).with(0.1) do
      raise Interrupt if changes.empty?

      changes.shift.call
    end
    command.run
  end

  def refresh_account(command, price:, size:, collateral:)
    stub_responses(
      private_client,
      positions: [position(side: 'BUY', price: price, size: size)],
      collateral: { 'collateral' => collateral }
    )
    command.send(:update_balance)
  end

  def capture_stdout
    original = $stdout
    reader, writer = IO.pipe
    $stdout = writer
    yield
    writer.close
    reader.read
  ensure
    $stdout = original
    writer.close unless writer.closed?
    reader.close
  end

  def with_full_stderr
    original = $stderr
    reader, writer = IO.pipe
    $stderr = writer
    nil while writer.write_nonblock('x' * 4096, exception: false) != :wait_writable
    nil while writer.write_nonblock('x', exception: false) != :wait_writable
    yield reader
  ensure
    $stderr = original
    writer.close
    reader.close
  end
end
